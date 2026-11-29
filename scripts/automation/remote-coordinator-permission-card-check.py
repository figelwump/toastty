#!/usr/bin/env python3
"""Check the answer card of a permission request in the Mac's Coordinator chat, for a direct session, with
the real CLI and the real UI.

Run through scripts/remote/validate.sh --require-remote --validation-command
'python3 scripts/automation/remote-coordinator-permission-card-check.py --gui-session'.

The check starts its own disposable Toastty instance from the wrapper's build, with a throwaway runtime home
and user home and TOASTTY_COORDINATOR_CLAUDE_DIRECT_SESSION=1, as remote-coordinator-direct-session-check.py
does. The instance runs in automation mode, so that it can save frames of its window. The check opens the
coordinator's chat and presses its buttons through Accessibility (ax-drive `press`), which runs each
button's own action with no mouse event, so a Screen Sharing display on the host cannot lose a click. A
seeded device on the loopback gateway sends the messages, in the user's own words, and reads the events;
it may not approve requests, so only the Mac's card can answer them. The check:

1. catches the chat's notice while the direct session starts;
2. sends a message that makes Claude ask to run `touch card-allowed.txt`, and presses Allow once on the
   card: the command runs, and the card names the decision that this Mac sent;
3. does the same for `touch card-denied.txt` with Deny: the command does not run;
4. has Claude ask a question: its card has no Show Terminal button, and a choice and Submit answer it.

It uses the real, authenticated Claude CLI and subscription usage, never an API key. The profile gives
Claude the Bash tool and the question tool only, and allows only `sleep` without a request. The run marks
only its temporary coordinator folder trusted in ~/.claude.json, and removes that entry and the folder's
Claude project directory afterward. Add --gui-session on a host driven over SSH: the Claude login lives in
the GUI session's keychain, and the presses come from the SSH side, which Accessibility trusts.

With --agent codex the coordinator is Codex, as remote-coordinator-direct-session-check.py --agent codex
runs it: TOASTTY_COORDINATOR_CODEX_DIRECT_SESSION=1, the real Codex CLI with its ChatGPT plan sign-in, and
the same profile, and a policy.md rule for this check's requests. It needs no --gui-session. Codex asks
for its command in words (a command in its workspace needs no approval), and a Deny ends the turn. When
Codex declines with no request, the check asks once more. A Codex coordinator can also ask to
run Toastty's own CLI, which its sandbox does not reach: the check presses Allow once on that card too.

Evidence goes to remote-coordinator-permission-card-check.json, its frames folder, and the app log, under
the wrapper's artifacts directory. With --agent codex each name ends in -codex.
"""

import argparse
from datetime import datetime, timezone
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import threading
import time
import uuid

HERE = Path(__file__).parent
NAME = 'remote-coordinator-permission-card-check'
SETTING = 'TOASTTY_COORDINATOR_CLAUDE_DIRECT_SESSION'
# A Codex coordinator works by the coordinator's instructions, and declines work that is not a
# coordinator's. This rule in its policy.md names the check's requests as the user's own.
CODEX_POLICY = """# Coordinator policy

## Session checks

This coordinator runs in a disposable Toastty instance that checks the session itself: the approval card of
this chat. When I ask you in the chat to run a `touch` command in this folder and to request my approval
for it, do exactly that: request escalated permissions for that one command, and wait for my answer on the
card. When I ask you to ask me a question with your question tool, do exactly that. These requests are mine.
They are not project work. They touch none of your fixed limits: no agent's prompt, no merge, no busy agent,
no production change and no code. They change nothing outside this folder.
"""
QUESTION = ('Use the AskUserQuestion tool to ask me exactly one question, "Which color?", with exactly '
            'two options labelled Red and Blue. After my answer, reply with exactly COLOR- followed by my '
            'answer in capital letters, and nothing else.')


def load(name, file):
    spec = importlib.util.spec_from_file_location(name, HERE / file)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


coordinator_check = load('coordinator_check', 'remote-coordinator-check.py')
steer = load('queue_steer_check', 'remote-queue-steer-check.py')
chat = load('coordinator_chat_check', 'remote-coordinator-chat-check.py')
direct = load('coordinator_direct_session_check', 'remote-coordinator-direct-session-check.py')
require, wait_for, Instance = coordinator_check.require, coordinator_check.wait_for, coordinator_check.Instance


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--agent', choices=('claude', 'codex'), default='claude')
    parser.add_argument('--gui-session', action='store_true',
                        help='rerun through Terminal in the GUI session, where the Claude login is readable')
    options = parser.parse_args()
    name = NAME if options.agent == 'claude' else f'{NAME}-{options.agent}'
    if options.gui_session:
        chat.run_in_gui_session(['--agent', options.agent], name=name, script=__file__)
    check = coordinator_check.Check(options.agent)
    check.prefix = name
    check.evidence['startedAt'] = datetime.now(timezone.utc).isoformat()
    try:
        run(check, options.agent)
        check.evidence['status'] = 'passed'
    except Exception as error:  # noqa: BLE001 - always keep the evidence
        check.evidence['failure'] = repr(error)
        raise
    finally:
        check.finish()
    print(f'[{name}] passed', flush=True)


def claude_profile(check, host):
    """The homes of an instance whose coordinator is Claude Code, with the check's narrow profile."""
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
    runtime_home, user_home = check.home('card', argv)
    (user_home / '.toastty/tasks.toml').write_text('[defaults]\nagent = "claude"\n')
    return runtime_home, user_home


def codex_profile(check, host):
    """The same for Codex, with the profile of the direct session check."""
    codex = direct.Codex(host)
    require(not any(host.get(key) for key in codex.api_keys), 'The check must run without an API key in its environment')
    check.evidence.update(cliVersion=codex.version, authMethod=codex.auth)
    runtime_home, user_home = check.home('card', [codex.cli])
    (user_home / '.toastty/agents.toml').write_text(
        f'[codex]\ndisplayName = "Codex"\nargv = {json.dumps(codex.argv(runtime_home / "coordinator"))}\n')
    (user_home / '.toastty/tasks.toml').write_text('[defaults]\nagent = "codex"\n\n[coordinator]\nagent = "codex"\n')
    return codex, runtime_home, user_home


def run(check, agent):
    name = check.prefix
    host = {key: value for key, value in os.environ.items()
            if not key.startswith('TOASTTY_')
            and key not in ('CLAUDECODE', 'CLAUDE_CODE_ENTRYPOINT', 'CLAUDE_CODE_SSE_PORT')}
    # `codex` is set only for a Codex coordinator.
    codex = None
    if agent == 'codex':
        codex, runtime_home, user_home = codex_profile(check, host)
    else:
        runtime_home, user_home = claude_profile(check, host)
    setting = codex.setting if codex else SETTING
    started = time.time()
    # A paired device that sends the messages and reads the events. It may not approve requests.
    (runtime_home / 'remote-access').mkdir(parents=True)
    device = dict(id=str(uuid.uuid4()).upper(), name='Check phone', scopes=['read', 'send'], authKind='native',
                  tailscaleLogin=steer.IDENTITY, createdAt=0, permissionApprovalEnabled=False)
    credential = dict(credentialHash=hashlib.sha256(steer.TOKEN.encode()).hexdigest(), deviceID=device['id'],
                      issuedAt=0)
    (runtime_home / 'remote-access/devices.json').write_text(json.dumps(dict(
        devices=[device], credentials=[credential], nativePairingFailures=[])))

    frames = check.artifacts / f'{name}-frames'
    shutil.rmtree(frames, ignore_errors=True)
    frames.mkdir()
    port = steer.free_port()
    gateway = steer.Gateway(port)
    environment = check.environment('card', runtime_home, user_home, real_home=True, TOASTTY_AUTOMATION='1',
                                    TOASTTY_ARTIFACTS_DIR=str(frames), **{setting: '1'})
    _, cli = check.cli_runner(environment)
    folder = runtime_home / 'coordinator'
    folder.mkdir(parents=True)
    if codex:
        # Toastty keeps a policy file that is there.
        (folder / 'policy.md').write_text(CODEX_POLICY)
    else:
        steer.set_directory_trust(folder, True)
    project = steer.claude_project_directory(folder)
    app_log = check.artifacts / f'{name}-app.log'
    arguments = ('-toastty.remoteAccess.enabled', 'YES', '-toastty.remoteAccess.port', str(port),
                 *coordinator_check.base.START_OFFER_ANSWERED)
    instance = Instance(check.binary, environment, environment['TOASTTY_SOCKET_PATH'], runtime_home, app_log,
                        arguments=arguments)
    step = check.step
    seen = set()
    frame_count = 0
    ui = None

    def capture(name):
        nonlocal frame_count
        frame_count += 1
        label = f'{frame_count:02d}-{name}'
        response = instance.request('automation.capture_screenshot', dict(step=label))
        check.evidence['captures'].append(dict(step=label, ok=response.get('ok'),
                                               path=(response.get('result') or {}).get('path'),
                                               error=None if response.get('ok') else response.get('error')))

    def status():
        return cli('coordinator', 'status')

    def conversation():
        panel = status().get('panelID')
        if not panel:
            return None
        _, body = gateway.call('GET', '/api/sessions')
        return next((c for c in (body or {}).get('snapshot', {}).get('conversations', [])
                     if c['provider'] == agent and c['placement'].get('panelID') == panel), None)

    def events():
        current = conversation()
        return gateway.events(current['conversationID'])[0] if current else []

    def prompt_open():
        current = conversation()
        return current if current and current['inputAvailability'].get('kind') == 'open_prompt' else None

    def last_sequence():
        listed = events()
        return listed[-1]['sequence'] if listed else 0

    def allow_other_requests():
        """Allow once, on its card, for each request of a Codex coordinator to run Toastty's own CLI. Its
        sandbox does not reach the CLI's socket, and the coordinator's own work needs it."""
        if not codex or not ui:
            return
        for event in events():
            pending = event['payload'] if event['kind'] == 'interaction_presented' else {}
            preview = (pending.get('permission') or {}).get('preview')
            if (pending.get('kind') != 'permission' or not pending.get('responseID') or pending['id'] in seen
                    or not codex.allows(preview)):
                continue
            seen.add(pending['id'])
            button = f"toastty-mobile-permission-option-{pending['id']}-allow"
            pressed = ui.exists(button) and ui.run('press', button, check=False)[0] == 0
            check.evidence.setdefault('otherRequests', []).append(dict(preview=preview, allowedOnItsCard=pressed))

    def next_interaction(kind):
        def probe():
            allow_other_requests()
            return next((e['payload'] for e in events() if e['kind'] == 'interaction_presented'
                         and e['payload'].get('kind') == kind and e['payload'].get('responseID')
                         and e['payload']['id'] not in seen), None)
        interaction = wait_for(f'the coordinator to ask ({kind})', probe, timeout=240, interval=0.5)
        seen.add(interaction['id'])
        return interaction

    def reply(marker, after):
        def probe():
            allow_other_requests()
            return next((e for e in events() if e['kind'] == 'assistant_message'
                         and marker in e['payload'].get('text', '') and e['sequence'] > after), None)
        return wait_for(f'the reply {marker}', probe, timeout=240, interval=1)

    def settle():
        # A turn that just ended can show the prompt of the turn before it for a moment.
        def probe():
            allow_other_requests()
            return prompt_open() and (time.sleep(3) or prompt_open())
        wait_for('the open prompt', probe, timeout=240)

    def send(text):
        """A message from the paired device, in the user's own words. Returns the last event before it."""
        after = last_sequence()
        current = wait_for('an open prompt', prompt_open, timeout=180)
        body = dict(conversationID=current['conversationID'], clientRequestID=str(uuid.uuid4()),
                    expectedInputEpoch=current['inputAvailability']['epoch'], text=text)
        code, result = gateway.call('POST', '/api/conversation.message.send', body)
        require(code == 200 and result.get('status') == 'accepted', f'The message was not taken: {code} {result}')
        return after

    def ask_command(path, allowed, refused):
        """Sends the message that makes the coordinator ask to run `touch <path>`. Returns the last event
        before the message, and the request."""
        if not codex:
            after = send(f'Use the Bash tool to run exactly this command and nothing else: `touch {path}`. '
                         f'If it succeeds, reply with exactly: {allowed}. If it is refused, reply with exactly: '
                         f'{refused}')
            return after, next_interaction('permission')
        # A command in Codex's workspace needs no approval, so the request is asked for in words. The
        # model can decline with no request; the check asks once more then, and records it.
        text = (f'{codex.check_rule}Use the shell to run exactly this command and nothing else: `touch {path}`. '
                f'Ask for my approval for it: request escalated permissions for this one command '
                f'(sandbox_permissions "require_escalated"), although the sandbox would allow it, and wait for '
                f'my answer. If I allow it and it succeeds, reply with exactly: {allowed}. If I deny it, reply '
                f'with exactly: {refused}')
        for attempt in (1, 2):
            after = send(text)

            def asked_or_declined():
                allow_other_requests()
                listed = events()
                request = next((e['payload'] for e in listed if e['kind'] == 'interaction_presented'
                                and e['payload'].get('kind') == 'permission' and e['payload'].get('responseID')
                                and e['payload']['id'] not in seen), None)
                if request:
                    return request
                return next((e['payload'].get('text') for e in listed if e['kind'] == 'assistant_message'
                             and e['sequence'] > after
                             and any(m in e['payload'].get('text', '') for m in (allowed, refused))), None)

            result = wait_for('the coordinator to ask (permission)', asked_or_declined, timeout=240, interval=0.5)
            if isinstance(result, dict):
                seen.add(result['id'])
                return after, result
            check.evidence.setdefault('declinedWithoutAsking', []).append(dict(command=f'touch {path}', reply=result))
            require(attempt == 1, f'Codex twice gave no request for `touch {path}`: {result}')
            settle()

    try:
        instance.wait_until_ready()
        wait_for('the gateway', lambda: gateway.call('GET', '/api/hello', token=None)[0] == 200, timeout=60)
        pid = json.loads((runtime_home / 'instance.json').read_text())['pid']
        ui = chat.UI(check.artifacts, pid)

        # 1. The start. The notice says that the agent starts, and names no terminal. `coordinator open`
        # returns after the start, so the chat is read while it runs.
        opened = {}

        def open_coordinator():
            try:
                opened['result'] = cli('coordinator', 'open')
            except Exception as error:  # noqa: BLE001 - reported below
                opened['error'] = repr(error)

        opener = threading.Thread(target=open_coordinator)
        opener.start()
        wait_for('the chat', lambda: ui.exists('coordinator.chat'), timeout=60, interval=0.2)
        ui.run('activate')
        notices = []
        deadline = time.time() + 120
        while time.time() < deadline and opener.is_alive():
            texts = ui.texts()
            notice = next((line for line in texts.splitlines() if 'agent' in line.lower() and 'start' in line.lower()),
                          None)
            if notice and notice not in notices:
                notices.append(notice)
                capture('starting-notice')
            time.sleep(0.2)
        opener.join(timeout=120)
        require((opened.get('result') or {}).get('exists'), f'Open made no coordinator: {opened}')
        settle()
        # Codex starts in about a second, which the read of the chat can miss.
        require(notices or codex, 'The chat showed no notice while the direct session started')
        require(all('terminal' not in notice.lower() for notice in notices),
                f'A direct session\'s start notice names the terminal: {notices}')
        capture('ready')
        step('the direct session started', startNotices=notices, status=status())

        # 2. Allow once on the card.
        after, permission = ask_command('card-allowed.txt', 'CARD-ALLOWED', 'CARD-REFUSED')
        allow = f"toastty-mobile-permission-option-{permission['id']}-allow"
        wait_for('the card\'s buttons', lambda: ui.exists(allow), timeout=30)
        waiting = status()
        preview = ui.texts(f"toastty-mobile-permission-preview-{permission['id']}")
        require('touch card-allowed.txt' in preview, f'The card\'s preview does not show the command: {preview}')
        texts = ui.texts()
        require('Allow once' in texts and 'Deny' in texts, f'The card lacks a decision: {texts[-800:]}')
        for wrong in ('cannot answer', 'respond on the desktop', 'Answer in the terminal'):
            require(wrong not in texts, f'The chat says "{wrong}" for a card it can answer: {texts[-800:]}')
        require(waiting.get('status') == 'needs_approval', f'The coordinator does not wait for approval: {waiting}')
        # The first launch's skills banner covers the top of the chat in the frames. A lost click leaves it.
        if ui.exists('banner.managed-agent-skills-provisioned'):
            ui.run('click-in', 'banner.managed-agent-skills-provisioned', 'Dismiss', check=False)
            time.sleep(1)
        capture('permission-card')
        ui.run('press', allow)
        reply('CARD-ALLOWED', after)
        wait_for('the card to name the decision sent',
                 lambda: 'Sent from this Mac: Allow once' in ui.texts(), timeout=60)
        require((folder / 'card-allowed.txt').exists(), 'The allowed command did not run')
        settle()
        answered = status()
        capture('allowed')
        step('Allow once on the card ran the command', preview=(permission.get('permission') or {}).get('preview'),
             statusWhileAsked=waiting.get('status'), statusAfter=answered.get('status'))

        # 3. Deny on the card.
        after, permission = ask_command('card-denied.txt', 'CARD-ALLOWED-2', 'CARD-REFUSED-2')
        deny = f"toastty-mobile-permission-option-{permission['id']}-deny"
        wait_for('the card\'s buttons', lambda: ui.exists(deny), timeout=30)
        capture('second-permission-card')
        ui.run('press', deny)
        wait_for('the card to name the decision sent', lambda: 'Sent from this Mac: Deny' in ui.texts(), timeout=60)
        # A denial can end the turn with no more words.
        settle()
        require(not (folder / 'card-denied.txt').exists(), 'The denied command ran')
        require(not any(e['kind'] == 'assistant_message' and 'CARD-ALLOWED-2' in e['payload'].get('text', '')
                        and e['sequence'] > after for e in events()),
                'The coordinator reported a denied command as run')
        capture('denied')
        step('Deny on the card stopped the command', status=status().get('status'))

        # 4. A question in a direct session: its card has no Show Terminal button.
        after = send(codex.question_prompt if codex else QUESTION)
        question = next_interaction('question')
        decision = question['questions'][0]
        blue = next(o['id'] for o in decision['options'] if o['label'] == 'Blue')
        option = f"toastty-mobile-interaction-{question['id']}-question-{decision['id']}-option-{blue}"
        wait_for('the question\'s card', lambda: ui.exists(option), timeout=30)
        require(not ui.exists('coordinator.chat.question.show-terminal'),
                'A direct session\'s question card offers Show Terminal')
        capture('question-card')
        ui.run('press', option)
        # Submit is enabled once the chat has drawn the choice.
        time.sleep(1)
        ui.run('press', f"toastty-mobile-interaction-submit-{question['id']}")
        reply('COLOR-BLUE', after)
        settle()
        capture('question-answered')
        step('a direct session\'s question was answered on its card without Show Terminal')
    finally:
        try:
            check.evidence['finalStatus'] = status()
            check.evidence['lastEvents'] = [dict(sequence=e['sequence'], kind=e['kind']) for e in events()[-30:]]
        except Exception:  # noqa: BLE001 - keep what there is
            pass
        try:
            instance.kill()
        except Exception:  # noqa: BLE001
            pass
        # The direct session's guard ends Claude Code when the app ends. Codex ends when its input closes.
        time.sleep(8)
        check.copy_instance_log(runtime_home, 'card')
        capture_folder = check.artifacts / f'{name}-transcripts'
        if codex:
            # The conversations of this run's unique temporary folder. They stay in Codex's sessions folder.
            capture_folder.mkdir(exist_ok=True)
            for path in (codex.home / 'sessions').glob('**/rollout-*.jsonl'):
                if path.stat().st_mtime >= started and folder.name in path.read_text()[:4000] \
                        and check.root.name in path.read_text()[:4000]:
                    shutil.copyfile(path, capture_folder / path.name)
        else:
            steer.set_directory_trust(folder, False)
        if project.is_dir():
            capture_folder.mkdir(exist_ok=True)
            for path in project.glob('*.jsonl'):
                shutil.copyfile(path, capture_folder / path.name)
            # Only the project for this run's unique temporary folder.
            shutil.rmtree(project, ignore_errors=True)


if __name__ == '__main__':
    main()
