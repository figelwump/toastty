#!/usr/bin/env python3
"""Check the coordinator's Claude Code agent as a direct session, with the real CLI.

Run through scripts/remote/validate.sh --require-remote --validation-command
'python3 scripts/automation/remote-coordinator-direct-session-check.py --gui-session'.

The check starts its own disposable Toastty instance from the wrapper's
build, with a throwaway runtime home and user home, and with
TOASTTY_COORDINATOR_CLAUDE_DIRECT_SESSION=1: the coordinator's Claude Code
agent is then a process of Toastty's own, with no terminal between them. It
uses the real, authenticated Claude CLI and subscription usage, and never an
API key. Three seeded devices stand in for paired iPhones on the loopback
gateway: two may approve permission requests, one may not. The installed
production app is not touched.

Two parts use the app's real window, through ax-drive: Continue in Terminal
in the "…" menu of the coordinator's panel, and Sign In on the notice of a
start that failed for no sign-in. They press the controls through
Accessibility, with no mouse event, so a notification that covers part of
the screen does not stop them. They bring the check's app to the front and
need the remote Mac's screen unlocked. The sign-in part runs the real
Claude Code with an empty config folder, so it has no sign-in, and a
stand-in for `claude auth login`, which needs a person at a browser.

The profile gives Claude the Bash tool and the question tool only, and allows
only commands that start with `sleep` without a request. The run marks only
its temporary coordinator folder trusted in ~/.claude.json, and removes that
entry and the folder's Claude project directory afterward. Add --gui-session
on a host driven over SSH: the Claude login lives in the GUI session's
keychain.

The last part, the streamed text, launches the app once more in automation
mode, which can draw its window into a file, and keeps those pictures.

Evidence goes to remote-coordinator-direct-session-check.json, with the app
logs, Claude's transcripts and the pictures, under the wrapper's artifacts
directory. Add --part <name> (such as streamed_text), once or more, to run
only those parts after the start.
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
import subprocess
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

SETTING = 'TOASTTY_COORDINATOR_CLAUDE_DIRECT_SESSION'
SECOND_TOKEN = base64.urlsafe_b64encode(os.urandom(32)).decode().rstrip('=')
NO_APPROVAL_TOKEN = base64.urlsafe_b64encode(os.urandom(32)).decode().rstrip('=')
WAKE = '[Toastty] Wake'


def word(marker):
    return f'Use no tools. Reply with exactly this one word and nothing else: {marker}'


def sleeps(count, marker):
    return (f'Use the Bash tool to run `sleep 4` {count} separate times, one tool call per sleep. Do not combine '
            f'the sleeps and do not stop early. When all are done, reply with exactly: {marker}')


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--gui-session', action='store_true',
                        help='rerun through Terminal in the GUI session, where the Claude login is readable')
    parser.add_argument('--part', action='append', default=[], metavar='NAME',
                        help='run only this part after the start, such as streamed_text; give it once for each part')
    options = parser.parse_args()
    if options.gui_session:
        # This process serves the clicks of the two parts that use the real window.
        chat_check.run_in_gui_session([argument for name in options.part for argument in ('--part', name)],
                                      name='remote-coordinator-direct-session-check', script=__file__, timeout=3600)
    check = coordinator_check.Check('claude')
    check.prefix = 'remote-coordinator-direct-session-check'
    check.evidence['startedAt'] = datetime.now(timezone.utc).isoformat()
    try:
        run(check, options.part)
        check.evidence['status'] = 'passed'
    except Exception as error:  # noqa: BLE001 - always keep the evidence
        check.evidence['failure'] = repr(error)
        raise
    finally:
        check.finish()
    print('[coordinator-check] passed (direct session)', flush=True)


def run(check, only=()):
    host = {key: value for key, value in os.environ.items()
            if not key.startswith('TOASTTY_')
            and key not in ('CLAUDECODE', 'CLAUDE_CODE_ENTRYPOINT', 'CLAUDE_CODE_SSE_PORT')}
    claude = shutil.which('claude') or str(Path.home() / '.local/bin/claude')
    require(Path(claude).is_file(), 'Claude CLI is not installed; install and authenticate it on the remote host')
    version = subprocess.check_output([claude, '--version'], text=True, timeout=30, env=host).strip()
    auth = subprocess.run([claude, '--safe-mode', '--setting-sources', '', 'auth', 'status', '--json'],
                          capture_output=True, text=True, timeout=30, env=host)
    require(auth.returncode == 0 and json.loads(auth.stdout).get('loggedIn'),
            'Claude CLI needs an interactive login on the remote host; add --gui-session over SSH')
    require(not any(host.get(key) for key in ('ANTHROPIC_API_KEY', 'ANTHROPIC_AUTH_TOKEN')),
            'The check must run without an API key in its environment')
    check.evidence.update(cliVersion=version, authMethod=json.loads(auth.stdout).get('authMethod'))

    # Only this disposable app sees the profile. Any Bash command but `sleep` asks first.
    argv = [claude, '--setting-sources=', '--permission-mode', 'default', '--allowedTools', 'Bash(sleep:*)',
            '--tools', 'Bash,AskUserQuestion', '--strict-mcp-config']
    runtime_home, user_home = check.home('direct', argv)
    # The real model list is the user's; the check names none.
    (user_home / '.toastty/tasks.toml').write_text('[defaults]\nagent = "claude"\n')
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
    direct = check.environment('direct', runtime_home, user_home, real_home=True,
                               TOASTTY_TEST_TERMINAL_ANSWERS_AS_USER='1', **{SETTING: '1'})
    terminal = {key: value for key, value in direct.items() if key != SETTING}
    _, cli = check.cli_runner(direct)
    folder = runtime_home / 'coordinator'
    folder.mkdir(parents=True)
    steer.set_directory_trust(folder, True)
    project = steer.claude_project_directory(folder)
    app_log = check.artifacts / f'{check.prefix}-app.log'
    arguments = ('-toastty.remoteAccess.enabled', 'YES', '-toastty.remoteAccess.port', str(port),
                 *coordinator_check.base.START_OFFER_ANSWERED)
    step = check.step
    # `deny` is on while a turn that the check did not write may ask for a command, as a wake's turn can.
    state = dict(instance=None, counter=0, log_offset=0, pids=set(), deny=False, denied=[])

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

    def app_pid():
        return state['instance'].process.pid

    def stream_processes(parent=None):
        """Claude Code processes in stream-json mode: all of this user's, or the children of `parent`."""
        rows = []
        for line in subprocess.check_output(['ps', '-axo', 'pid=,ppid=,command='], text=True).splitlines():
            parts = line.split(None, 2)
            if len(parts) == 3 and '--input-format stream-json' in parts[2]:
                rows.append(dict(pid=int(parts[0]), ppid=int(parts[1]), command=parts[2]))
        rows = [row for row in rows if parent is None or row['ppid'] == parent]
        if parent is not None:
            state['pids'].update(row['pid'] for row in rows)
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
                     if c['provider'] == 'claude' and c['placement'].get('panelID') == panel), None)

    def events():
        current = conversation()
        return gateway.events(current['conversationID'])[0] if current else []

    def find(predicate, description, timeout=180, after=None):
        """The first event that matches, among those after the event `after`."""
        def probe():
            listed = events()
            if state['deny']:
                deny_requests(listed)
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

    def transcript_records():
        records = []
        for path in sorted(project.glob('*.jsonl')) if project.is_dir() else []:
            for line in path.read_text().splitlines():
                try:
                    records.append(json.loads(line))
                except json.JSONDecodeError:
                    pass
        return records

    def user_texts():
        """Each message that Claude received as the user's, in the order of the transcript, once per record."""
        texts, seen = [], set()
        for record in transcript_records():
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

    def deny_requests(listed):
        """Denies each open permission request, as a user would who is asked for a command that the check
        does not allow."""
        for event in listed:
            pending = event['payload'] if event['kind'] == 'interaction_presented' else {}
            if pending.get('kind') == 'permission' and pending.get('responseID') and pending['id'] not in seen:
                seen.add(pending['id'])
                state['denied'].append(dict(preview=(pending.get('permission') or {}).get('preview'),
                                            result=phone_answer(pending, 'decision', 'deny')))

    def settle(timeout=240):
        """Waits for the open prompt, and denies each permission request on the way."""
        deadline, since = time.time() + timeout, None
        while time.time() < deadline:
            deny_requests(events())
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
        started = log_records('Started a Claude Code process for a direct session')[-1]
        require(ready.get('plan') not in (None, '', 'none'), f'The session started without a Claude plan: {ready}')
        require(started.get('resumes') == ('true' if resumes else 'false'), f'Unexpected resume state: {started}')
        current = wait_for('the coordinator to run', lambda: (s := status()).get('agentState') == 'running' and s,
                           timeout=120)
        children = stream_processes(app_pid())
        require(len(children) == 1 and str(children[0]['pid']) == started.get('pid'),
                f'Expected one Claude Code process of the app in stream-json mode: {children} {started}')
        text = screen()
        require('for shortcuts' not in text and 'shift+tab to cycle' not in text,
                f'The terminal shows Claude Code, but the session is direct:\n{text[-800:]}')
        wait_for('the open prompt', prompt_open, timeout=120)
        return dict(log=ready, process=children[0], status=current, terminal=text[-300:])

    ui = chat_check.UI(check.artifacts, 0)

    def capture(name, right=0):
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
            capture(picture, right=110)
        ui.run('press-label', 'Continue in Terminal')

    def kill_app(child_deadline):
        """Kills the app as a crash does. Returns the seconds until its Claude Code process was gone too."""
        children = stream_processes(app_pid())
        coordinator_check.wait_for_layout(runtime_home, '"isCoordinator"', '"resumeRecord"')
        state['instance'].kill()
        began = time.time()
        for child in children:
            wait_for(f"the Claude Code process {child['pid']} to end after the app's death",
                     lambda pid=child['pid']: not alive(pid), timeout=child_deadline, interval=0.5)
        return dict(children=[c['pid'] for c in children], seconds=round(time.time() - began, 1))

    # 1. Start. The plan is known, and the checks of the start passed, before any message is taken.
    def start():
        launch(direct)
        opened = cli('coordinator', 'open', '--no-select')
        require(opened.get('exists'), f'Open made no coordinator: {opened}')
        first_start = started_direct(resumes=False)
        state['first'] = conversation()['conversationID']
        step('a direct session started with a Claude plan and no terminal agent', version=version, **first_start)

    # 2. A message from the phone: a receipt under its own ID, a reply, and the prompt opens.
    def phone_message():
        _, _, answer = ask(word('DIRECT-ONE'), 'DIRECT-ONE')
        step('a phone message got its receipt and its reply', reply=answer['payload'].get('text'))

    # 3. A message from the Mac's side, through the coordinator's queue. A phone that was away reads
    #    what it missed from its cursor.
    def mac_message():
        before, cursor = gateway.events(state['first'])
        sent = cli('coordinator', 'send', word('DIRECT-MAC'))
        require(sent.get('delivery') == 'sent', f'The message was not given at the open prompt: {sent}')
        reply('DIRECT-MAC', after=before[-1])
        wait_for('the prompt to open again', prompt_open, timeout=120)
        missed, _ = gateway.events(state['first'], after=cursor)
        kinds = [e['kind'] for e in missed]
        require('user_message' in kinds and 'assistant_message' in kinds,
                f'A phone that returns did not get the turn it missed: {kinds}')
        step('a message from the Mac ran a turn, and a returning phone read it from its cursor',
             sent=sent, missedKinds=kinds)

    # 4. A wake at the open prompt: Toastty's timer digest starts a turn.
    def idle_wake():
        state['deny'] = True
        timer = cli('coordinator', 'wake', '--in', '60s')['wake']
        wake_event = find(lambda e: e['kind'] == 'user_message' and e['payload'].get('text', '').startswith(WAKE),
                          'the timer digest', timeout=150)
        settle()
        after_wake = status()
        require(after_wake['wake']['nextWakeAt'] is None and after_wake['wake']['pendingTaskCount'] == 0,
                f'The digest did not clear the timer: {after_wake}')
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
        find(lambda e: e['kind'] == 'tool_started' and e['payload'].get('toolName') == 'Bash',
             'the first sleep', after=busy_receipt)
        turn_epoch = wait_for('the turn to run', working, timeout=60)['inputControl']['turnEpoch']
        queued_id = phone_send(word('QUEUED-OK'), 'queued', mode='queue', epoch=turn_epoch)
        mac_queued = cli('coordinator', 'send', word('MAC-QUEUED-OK'))
        require(mac_queued.get('delivery') == 'queued', f'A message during a turn was not queued: {mac_queued}')
        done = reply('ALL-TEN-DONE', after=busy_receipt, timeout=300)
        queued_receipt = receipt(queued_id, 'queue')
        require(queued_receipt['sequence'] > done['sequence'], 'The queued message ran inside the busy turn')
        early = [e for e in events() if busy_receipt['sequence'] < e['sequence'] < done['sequence']
                 and e['kind'] == 'user_message']
        require(not early, f'A message entered the busy turn: {early}')
        reply('QUEUED-OK', after=queued_receipt)
        mac_reply = reply('MAC-QUEUED-OK', after=done)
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
        find(lambda e: e['kind'] == 'tool_started' and e['payload'].get('toolName') == 'Bash',
             'the first sleep', after=busy_receipt)
        turn_epoch = wait_for('the turn to run', working, timeout=60)['inputControl']['turnEpoch']
        steer_id = phone_send('Change of plan: stop after the current sleep and reply with exactly: STEERED-OK',
                              'steer', mode='steer', epoch=turn_epoch)
        steer_receipt = receipt(steer_id, 'steer')
        reply('STEERED-OK', after=steer_receipt)
        wait_for('the prompt to open again', prompt_open, timeout=120)
        step('a steer entered the running turn', receiptSequence=steer_receipt['sequence'])

    # 7. Stop. The request is taken; the prompt opens when Claude Code reports the turn's end.
    def stopped_turn():
        busy_id = phone_send(sleeps(30, 'SHOULD-NOT-FINISH-EITHER'), 'stopped')
        busy_receipt = receipt(busy_id)
        find(lambda e: e['kind'] == 'tool_started' and e['payload'].get('toolName') == 'Bash',
             'the first sleep', after=busy_receipt)
        turn_epoch = wait_for('the turn to run', working, timeout=60)['inputControl']['turnEpoch']
        code, stopped = gateway.call('POST', '/api/conversation.interrupt', dict(
            protocolVersion='1.0', conversationID=state['first'], expectedTurnEpoch=turn_epoch))
        require(code == 200 and stopped.get('result') == dict(status='accepted'), f'Stop was not taken: {stopped}')
        after_stop = wait_for('the prompt to open after the stop', prompt_open, timeout=90)
        require(not any(e['kind'] == 'assistant_message' and 'SHOULD-NOT-FINISH-EITHER' in e['payload'].get('text', '')
                        for e in events()), 'The stopped turn ran to its end')
        ask(word('AFTER-STOP-OK'), 'AFTER-STOP-OK')
        step('a stop ended the turn and the next message ran', state=after_stop.get('state'))

    # 8. A permission request. A phone without approvals is refused. Then two phones answer at the
    #    same moment with different answers: one answer is taken, and the turn follows it.
    def permission_request():
        request_id = phone_send('Use the Bash tool to run exactly this command and nothing else: '
                                '`touch direct-allowed.txt`. If it succeeds, reply with exactly: TOUCH-RAN. '
                                'If it is refused, reply with exactly: TOUCH-REFUSED', 'permission')
        asked = receipt(request_id)
        permission = next_interaction('permission', 'the permission request')
        require('touch direct-allowed.txt' in (permission.get('permission') or {}).get('preview', ''),
                f'The request does not show the command: {permission}')
        waiting = status()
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
        require((folder / 'direct-allowed.txt').exists() == allowed, 'The command did not follow the answer taken')
        require(allowed or not any(e['kind'] == 'assistant_message' and 'TOUCH-RAN' in e['payload'].get('text', '')
                                   and e['sequence'] > asked['sequence'] for e in events()),
                'Claude reported a refused command as run')
        step('one of two answers to a permission request was taken, and the turn followed it',
             preview=permission['permission']['preview'], macStatus=waiting.get('status'),
             macStatusAfterAnswer=answered.get('status'), allow=allow, deny=deny, late=late)

    # 9. A question. The phone and the Mac answer at the same moment with different choices.
    def question():
        request_id = phone_send('Use the AskUserQuestion tool to ask me exactly one question, "Which color?", with '
                                'exactly two options labelled Red and Blue. After my answer, reply with exactly '
                                'COLOR- followed by my answer in capital letters, and nothing else.', 'question')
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
        step('one of the phone\'s and the Mac\'s answers to a question was taken', phone=phone, mac=mac, reply=winner,
             macStatus=waiting.get('status'), macStatusAfterAnswer=answered.get('status'))

    # A Claude Code command that answers with text, sent as a message: the answer shows as the
    # coordinator's message, and the prompt opens again.
    def text_command():
        request_id = phone_send('/model', 'model')
        answer = find(lambda e: e['kind'] == 'assistant_message' and 'Current model' in e['payload'].get('text', ''),
                      'the answer of /model', timeout=60)
        wait_for('the prompt to open after the command', prompt_open, timeout=60)
        step('a command that answers with text gave its answer as a message', request=request_id,
             answer=answer['payload'].get('text', '')[:200])

    # 10. Compaction at the open prompt, then one message: one turn.
    def compaction():
        compact_id = phone_send('/compact', 'compact')
        wait_for('the compaction to start and end', lambda: any(
            r.get('type') == 'system' and r.get('subtype') == 'compact_boundary' for r in transcript_records()),
            timeout=300, interval=2)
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
        child = stream_processes(app_pid())[0]['pid']
        conversation_id = conversation()['conversationID']
        show_coordinator()
        capture('handoff-01-chat-of-the-direct-session')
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
        capture('handoff-03-refused-during-a-turn')
        ui.run('press-label', 'OK')
        require(working(), f'The turn ended before the refusal, so the check proves nothing: {conversation()}')
        require(alive(child) and stream_processes(app_pid()), 'The refused handoff ended the direct session')
        reply('HANDOFF-BUSY-DONE', after=busy_receipt, timeout=400)
        settle()
        step('Continue in Terminal was refused while a turn ran, and the turn finished', refusal=refused)
        # After a turn, so that the conversation has its transcript file also when this part runs alone.
        files = sorted(p.name for p in project.glob('*.jsonl'))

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
        require(sorted(p.name for p in project.glob('*.jsonl')) == files,
                f'The terminal started another conversation: {sorted(p.name for p in project.glob("*.jsonl"))}')
        require(conversation()['conversationID'] == conversation_id, 'The chat got another conversation')
        # The chat reads the terminal's turn: the reply is in the conversation, and the prompt opens again.
        reply('QUEUED-FOR-TERMINAL')
        wait_for('the open prompt in the terminal', prompt_open, timeout=120)
        capture('handoff-04-claude-code-in-the-terminal')
        # Claude Code runs in the terminal: the header has Chat, and Terminal again once the chat shows.
        require(ui.has_label('Show Chat'), 'The header has no Chat button while the terminal shows')
        ui.run('press', 'coordinator.panel.mode-toggle')
        wait_for('the Terminal button in the header of the chat', lambda: ui.exists('coordinator.chat.composer')
                 and ui.exists('coordinator.panel.mode-toggle'), timeout=30)
        capture('handoff-05-terminal-button-for-claude-code-in-the-terminal')
        require(header_without_terminal, 'The header of the chat of a direct session had the Terminal button')
        step('Continue in Terminal moved the same conversation to the terminal, and the waiting message ran there',
             moved=moved, queued=queued, screen=screen()[-400:])

    # The way back: the setting is still on, so the next launch goes on with the conversation as a
    # direct session, and it has what was said in the terminal.
    def back_to_a_direct_session():
        conversation_id = conversation()['conversationID']
        files = sorted(p.name for p in project.glob('*.jsonl'))
        coordinator_check.wait_for_layout(runtime_home, '"isCoordinator"', '"resumeRecord"')
        state['instance'].kill()
        time.sleep(3)
        mark_log()
        launch(direct)
        resumed = started_direct(resumes=True)
        require(conversation()['conversationID'] == conversation_id, 'The relaunch gave the conversation a new ID')
        ask('Use no tools. A message in this conversation asked you for one word that starts with QUEUED. Reply '
            'with exactly that word and nothing else.', 'QUEUED-FOR-TERMINAL', 'memory-of-the-terminal')
        require(sorted(p.name for p in project.glob('*.jsonl')) == files,
                f'The relaunch started another conversation: {sorted(p.name for p in project.glob("*.jsonl"))}')
        step('the next launch went on with the conversation as a direct session', resumed=resumed['process']['command'][-200:])

    # 11. The conversation's place is gone: closing the coordinator's workspace ends the process.
    def closed_workspace():
        child = stream_processes(app_pid())[0]['pid']
        workspace_id = status()['workspaceID']
        state['instance'].request('app_control.run_action', dict(id='workspace.close', args=dict(workspaceID=workspace_id)))
        wait_for('the coordinator to be gone', lambda: not status().get('exists'), timeout=30)
        wait_for('the Claude Code process to end with its workspace', lambda: not alive(child), timeout=30)
        require(not stream_processes(app_pid()), f'A Claude Code process stayed: {stream_processes(app_pid())}')
        step('closing the workspace ended the Claude Code process', pid=child)

    # 12. A second start in the same app, then a crash at the open prompt. The relaunched app goes on
    #     with the same conversation, which remembers its first answer.
    def crash_at_the_prompt():
        if status().get('exists'):
            # The part before did not close the first coordinator. Go on with it.
            second_start = dict(log='the first coordinator, which is still open')
        else:
            mark_log()
            opened = cli('coordinator', 'open', '--no-select')
            require(opened.get('exists'), f'Open made no second coordinator: {opened}')
            second_start = started_direct(resumes=False)
            require(conversation()['conversationID'] != state.get('first'),
                    'The second coordinator has the conversation of the first')
        state['second'] = conversation()['conversationID']
        ask(word('SECOND-ONE'), 'SECOND-ONE')
        state['files'] = sorted(p.name for p in project.glob('*.jsonl'))
        death = kill_app(child_deadline=30)
        mark_log()
        launch(direct)
        resumed = started_direct(resumes=True)
        require('--resume' in resumed['process']['command'], f"Not resumed: {resumed['process']}")
        require(conversation()['conversationID'] == state['second'], 'The relaunch gave the conversation a new ID')
        history = events()
        require(any(e['kind'] == 'assistant_message' and 'SECOND-ONE' in e['payload'].get('text', '') for e in history),
                'The relaunched app does not show the conversation\'s history')
        _, got, _ = ask('Use no tools. What was the one word of your first answer in this conversation? Reply with '
                        'exactly that word and nothing else.', 'SECOND-ONE', 'memory')
        require(sorted(p.name for p in project.glob('*.jsonl')) == state['files'],
                f'The relaunch started another conversation: {sorted(p.name for p in project.glob("*.jsonl"))}')
        step('after a crash at the open prompt the same conversation went on', secondStart=second_start['log'],
             childEnded=death, resumed=resumed['process']['command'][-200:])

    # 13. A crash during a turn, right after a send. The message is in the conversation once, nothing
    #     is sent again, and the next message runs.
    def crash_during_a_turn():
        crash_text = sleeps(30, 'SHOULD-NOT-FINISH-AFTER-CRASH')
        crash_id = phone_send(crash_text, 'crash')
        crash_receipt = receipt(crash_id)
        find(lambda e: e['kind'] == 'tool_started' and e['payload'].get('toolName') == 'Bash',
             'the first sleep', after=crash_receipt)
        # A process that went on with the turn would write to the same transcript as the resumed one.
        death = kill_app(child_deadline=15)
        tool_calls = crashed_turn_tool_calls()
        mark_log()
        launch(direct)
        started_direct(resumes=True)
        # The relaunch read the cut-off message against Claude's transcript: Claude had taken it.
        recovered = log_records("Read the direct session's unfinished turn against its transcript")
        require(recovered and recovered[-1].get('taken') == '1' and recovered[-1].get('resumes') == 'true',
                f'The relaunch did not find the cut-off turn: {recovered}')
        time.sleep(15)
        copies = [t for t in user_texts() if 'SHOULD-NOT-FINISH-AFTER-CRASH' in t]
        require(len(copies) == 1, f'The message of the crashed turn is in the transcript {len(copies)} times')
        ask(word('AFTER-CRASH-OK'), 'AFTER-CRASH-OK', 'after-crash')
        copies = [t for t in user_texts() if 'SHOULD-NOT-FINISH-AFTER-CRASH' in t]
        require(len(copies) == 1, f'The message of the crashed turn was sent again: {len(copies)} copies')
        require(crashed_turn_tool_calls() == tool_calls,
                f'The turn went on after the crash: {tool_calls} tool calls then, {crashed_turn_tool_calls()} now')
        step('after a crash during a turn nothing was sent again and the next message ran', childEnded=death,
             toolCallsOfTheCutOffTurn=tool_calls)

    def crashed_turn_tool_calls():
        return sum(1 for r in transcript_records() if r.get('type') == 'assistant'
                   for block in (r.get('message') or {}).get('content') or []
                   if isinstance(block, dict) and block.get('type') == 'tool_use'
                   and 'sleep 4' in json.dumps(block.get('input')))

    # 14. The way back: with the setting off, the same conversation goes on in the terminal.
    def terminal_again():
        kill_app(child_deadline=30)
        mark_log()
        launch(terminal)
        wait_for('Claude Code to be resumed in the terminal',
                 lambda: (s := status()).get('agentState') == 'running' and s.get('sessionID') and s, timeout=180)

        def composer():
            text = screen()
            return text if '❯' in text and ('for shortcuts' in text or 'shift+tab to cycle' in text) else None

        wait_for("Claude Code's composer in the terminal", composer, timeout=180)
        require(not stream_processes(app_pid()) and not log_records('Started a Claude Code process for a direct session'),
                'A direct session started with the setting off')
        sent = cli('coordinator', 'send', word('TERMINAL-OK'))
        wait_for('the reply in the terminal', lambda: any(
            r.get('type') == 'assistant' and 'TERMINAL-OK' in json.dumps((r.get('message') or {}).get('content'))
            for r in transcript_records()), timeout=240, interval=2)
        require(sorted(p.name for p in project.glob('*.jsonl')) == state.get('files'),
                f'The terminal started another conversation: {sorted(p.name for p in project.glob("*.jsonl"))}')
        step('with the setting off the same conversation went on in the terminal', sent=sent, screen=screen()[-600:])

    # Sign In. Claude Code has no sign-in at this launch: the profile's command is a script that runs the
    # real Claude Code with an empty config folder until the check "signs in". Its `auth login` is a
    # stand-in for the real one, which needs a person at a browser: it waits for the check and then
    # leaves Claude Code signed in or not.
    def sign_in():
        files = sorted(p.name for p in project.glob('*.jsonl'))
        coordinator_check.wait_for_layout(runtime_home, '"isCoordinator"', '"resumeRecord"')
        state['instance'].kill()
        time.sleep(3)
        account = check.root / 'sign-in'
        (account / 'bin').mkdir(parents=True)
        # The config folder has no sign-in, and it has the user's conversations, as after a sign-out.
        config = account / 'config-without-a-sign-in'
        config.mkdir()
        (config / 'projects').symlink_to(project.parent, target_is_directory=True)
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
if [ -e "$state/signed-in" ]; then exec {json.dumps(claude)} "$@"; fi
CLAUDE_CONFIG_DIR="$state/config-without-a-sign-in" exec {json.dumps(claude)} "$@"
""")
        stand_in.chmod(0o755)
        (user_home / '.toastty/agents.toml').write_text(
            f'[claude]\ndisplayName = "Claude Code"\nargv = {json.dumps([str(stand_in), *argv[1:]])}\n')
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
        capture('sign-in-01-notice-with-sign-in')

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
        capture('sign-in-02-the-command-in-the-terminal')
        ui.run('press', 'coordinator.panel.mode-toggle')
        wait_for('the notice of the running sign-in', lambda: 'The sign-in runs' in ui.texts('coordinator.chat.notice'),
                 timeout=30)
        capture('sign-in-03-notice-while-the-sign-in-runs')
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
        require(sorted(p.name for p in project.glob('*.jsonl')) == files,
                f'The start after the sign-in began another conversation: {sorted(p.name for p in project.glob("*.jsonl"))}')
        capture('sign-in-04-the-coordinator-runs-after-the-sign-in')
        step('after the sign-in the coordinator started by itself and went on with its conversation',
             resumed=resumed['process']['command'][-200:], plan=resumed['log'].get('plan'))

    # 15. Streamed text. The app runs once more, in automation mode, which can draw its window into a
    #     file, with a new coordinator whose chat is on screen. The chat shows Claude's answer while
    #     Claude writes it, in several draws, and the answer's row takes its place. A sentence before
    #     a tool call becomes a note. A stop keeps the text so far as a note of the stopped turn. The
    #     end of the process takes the unfinished text away.
    def streamed_text():
        shows = "The chat shows the coordinator's answer while its agent writes it"
        ends = "The chat stopped showing the coordinator's live answer"
        frames = check.artifacts / f'{check.prefix}-frames'
        frames.mkdir(exist_ok=True)
        captures = []

        def capture(name, live=None):
            """Draws the window into a file. With `live`, also says whether that live answer still showed
            after the picture was taken: a picture of the text while Claude writes it must not show its row."""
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
        capture('streamed-text-0-before')

        story = ('Use no tools. Write a story of about 300 words about a lighthouse keeper, in four paragraphs. '
                 'Put one **bold** word in each paragraph. After the story write the one word ')
        idle_start = main_thread_cpu()
        time.sleep(5)
        idle = round(main_thread_cpu() - idle_start, 2)
        cpu_start, wall_start = main_thread_cpu(), time.time()
        got, shown = live_answer(story + 'DIRECT-STORY-END')
        time.sleep(1)
        first = capture('streamed-text-1-while-claude-writes', live=shown)
        require(first.get('liveAnswerStillShowed'), f'The answer was complete before the first picture: {first}')
        time.sleep(1.5)
        capture('streamed-text-2-more-text', live=shown)
        answer = reply('DIRECT-STORY-END', after=got)
        end = ended(shown)
        cpu, wall = round(main_thread_cpu() - cpu_start, 2), round(time.time() - wall_start, 1)
        require(end.get('reason') == 'row', f'The live answer did not end with its row: {end}')
        require(int(end.get('draws', 0)) >= 3, f'The text did not grow in the chat while Claude wrote it: {end}')
        wait_for('the prompt to open again', prompt_open, timeout=120)
        time.sleep(1)
        capture('streamed-text-3-the-finished-answer')
        step('the chat showed the answer while Claude wrote it, and its row took its place', live=end,
             answerCharacters=len(answer['payload'].get('text', '')), phase=answer['payload'].get('phase'),
             mainThreadCPUSeconds=cpu, wallSeconds=wall, mainThreadCPUSecondsOfFiveIdleSeconds=idle)

        # A sentence before a tool call: it shows while Claude writes it, and is a note of the turn's work
        # from the tool call on. The answer after the tool call is a new live text. The session has no
        # tool but the shell, and only `sleep` needs no approval. If Claude runs the command in the
        # background all the same, Claude Code starts one more turn by itself when the command ends: its
        # text is not a text of this turn.
        ended_before = len(log_records(ends))
        got, shown = live_answer('First write one sentence that says you will wait two seconds. Then run `sleep 2` with '
                                 'the Bash tool, in the foreground: do not run it in the background. Then reply with '
                                 'exactly: DIRECT-NOTE-END')
        last = reply('DIRECT-NOTE-END', after=got)
        wait_for('the prompt to open again', prompt_open, timeout=120)
        texts = [e for e in events() if e['kind'] == 'assistant_message'
                 and got['sequence'] < e['sequence'] <= last['sequence']]
        note_ends = wait_for('both live texts to end', lambda: len(log_records(ends)) >= ended_before + 2
                             and log_records(ends)[ended_before:ended_before + 2], timeout=30, interval=0.2)
        require([e['payload'].get('phase') for e in texts] == ['commentary', 'final'],
                f'Expected a note and an answer: {brief(texts)}')
        require(all(r.get('reason') == 'row' for r in note_ends) and len({r.get('serial') for r in note_ends}) == 2,
                f'Each text must end with its own row: {note_ends}')
        time.sleep(1)
        capture('streamed-text-4-a-note-is-folded-in-the-turn')
        step('a sentence before a tool call showed and became a note', live=note_ends, texts=brief(texts))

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
        require(len(notes) == 1 and notes[0]['payload'].get('phase') == 'commentary'
                and 'SHOULD-NOT-FINISH-STORY' not in notes[0]['payload'].get('text', ''),
                f'The stopped text is not one note of the stopped turn: {brief(notes)}')
        require(end.get('reason') == 'row', f'The stopped text did not end with its note\'s row: {end}')
        step('a stop kept the text so far as a note of the stopped turn', live=end,
             noteCharacters=len(notes[0]['payload'].get('text', '')))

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
        check.evidence['captures'] = captures
        require(all(c['ok'] for c in captures), f'A picture was not taken: {captures}')
        step('the end of the process took the unfinished text out of the chat', live=end,
             startFailure=status().get('startFailure'), captures=[c['path'] for c in captures])

    failures = []

    def brief(listed):
        return [dict(sequence=e['sequence'], kind=e['kind'],
                     **{key: (str(value)[:160] if key == 'text' else value) for key, value in e['payload'].items()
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
                 closed_workspace, crash_at_the_prompt, crash_during_a_turn, terminal_again, sign_in, streamed_text)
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
        check.evidence['claudeProcessesLeftAtTheEnd'] = left
        for pid in left:
            try:
                os.kill(pid, 15)
            except OSError:
                pass
        check.copy_instance_log(runtime_home, 'direct')
        steer.set_directory_trust(folder, False)
        if project.is_dir():
            capture = check.artifacts / f'{check.prefix}-transcripts'
            capture.mkdir(exist_ok=True)
            for path in project.glob('*.jsonl'):
                shutil.copyfile(path, capture / path.name)
            # Only the project for this run's unique temporary folder.
            shutil.rmtree(project, ignore_errors=True)


if __name__ == '__main__':
    main()
