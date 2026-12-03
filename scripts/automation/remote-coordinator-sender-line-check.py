#!/usr/bin/env python3
"""Check the line that the coordinator's chat draws for a message that
`toastty coordinator send` brought, through the real UI, with the real
Claude CLI as the coordinator.

Run through scripts/remote/validate.sh --require-remote --validation-command
'python3 scripts/automation/remote-coordinator-sender-line-check.py --gui-session'.
The run uses subscription usage and takes about 8 minutes. It needs the
remote Mac's screen unlocked.

The check reuses the setup of remote-coordinator-review-card-check.py: its
own instance of the wrapper's build, with a throwaway runtime home and user
home; the coordinator is the real, authenticated Claude CLI; the task's
agent is a fake. It does not touch the installed app.

A task's agent sends the coordinator a Markdown message with a block of
cards, with a real `toastty coordinator send` from its own session, and a
terminal command sends a message whose first line imitates Toastty's digest
line. The check proves from the chat's own Accessibility tree that:
- the task's message draws as one line: "From task <title> · <its first
  line> · <time>", and its other lines do not show;
- a click opens the whole message in place, as Markdown, with the block of
  cards as text and no card, and the line then shows only the sender and
  the time; a second click closes it;
- the terminal command's message draws as its own line, "From a terminal
  command · …", and its text does not draw as a Toastty line;
- the dock, beside the task's space, draws the same line, which opens and
  closes in the same way;
- after a relaunch, the chat draws the same closed line, which opens.

Evidence goes to the artifacts directory under
remote-coordinator-sender-line-check: result.json, the app log, Claude's
transcripts and, when the build can capture its windows, PNG frames under
frames/.
"""

import argparse
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time
import traceback

HERE = Path(__file__).resolve().parent
NAME = 'remote-coordinator-sender-line-check'
TITLE = 'Message cards 3: rows, stopped and released cards'
LINE = f'From task {TITLE} · Both are on main. · '
# The line's start in both states: open, it leaves the first line out.
SENDER = f'From task {TITLE} · '
HIDDEN = '1ae697d53'


def load(name, file):
    spec = importlib.util.spec_from_file_location(name, HERE / file)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


review = load('review_card_check', 'remote-coordinator-review-card-check.py')
quick, skill = review.quick, review.skill
require, wait_for = skill.require, skill.wait_for


def say(*parts):
    print(f'[{NAME}]', *parts, flush=True)


class Run(review.Run):
    """The review card check's instance and drivers, under this check's
    name."""

    def __init__(self, options, artifacts, bundle, claude):
        skill.Run.__init__(self, 'sender-line', 1, options, artifacts, bundle, claude)
        self.artifacts = artifacts
        self.frames = artifacts / 'frames'
        shutil.rmtree(self.frames, ignore_errors=True)
        self.frames.mkdir(parents=True)
        self.frame_count = 0
        self.captures = []
        self.steps = []
        self.ui = None
        # How often the chat shows the hidden marker while the line is
        # closed: the coordinator's answer can quote the message.
        self.baseline = 0
        # How each toggle reached the line: a click, or a press when the line
        # was out of view.
        self.toggles = []

    def send_as(self, task, text):
        """`coordinator send` from the task's own agent session, as its
        agent runs it; without a task, as a terminal command."""
        path = self.root / f'send-{time.time_ns()}.md'
        path.write_text(text)
        environment = dict(self.environment)
        if task is not None:
            agent = self.get(task)['agentState']
            environment.update(TOASTTY_SESSION_ID=agent['sessionID'], TOASTTY_PANEL_ID=agent['panelID'])
        done = subprocess.run([str(self.cli_path), '--json', 'coordinator', 'send', '--text-file', str(path)],
                              env=environment, capture_output=True, text=True, timeout=120)
        require(done.returncode == 0, f'coordinator send failed: {done.stdout} {done.stderr}')
        return json.loads(done.stdout).get('result') or {}

    def frame(self, identifier):
        code, output = self.ui.ax('frame', identifier, check=False)
        return tuple(map(float, output.split())) if code == 0 else None

    def line_is_open(self):
        return self.ui.chat().count(HIDDEN) > self.baseline

    def open_line_is_short(self):
        return self.ui.has_label(SENDER) and not self.ui.has_label(LINE)

    def check_closed(self, name):
        """Takes the closed line's count of the hidden marker. Unless the
        coordinator quoted the message, a closed line shows none of it."""
        chat = self.ui.chat()
        self.baseline = chat.count(HIDDEN)
        quoted = HIDDEN in self.said(self.turns())
        self.check(name, self.baseline == 0 or quoted, dict(quoted=quoted, chat=chat[-1500:]))

    def toggle_line(self, prefix, opens):
        """Clicks the line. Open, the row's element also covers the message
        under the line, so the click goes to the element's top. A long open
        message can push the line above the chat's top, as the chat keeps
        its end in view: then the line's own Accessibility press acts."""
        self.ui.activate()
        x, y, width, _ = map(float, self.ui.ax('label-frame', prefix)[1].split())
        chat = self.frame('toastty-mobile-transcript')
        if chat is None or chat[1] <= y + 10 <= chat[1] + chat[3]:
            self.ui.ax('click-at', int(x + width / 2), int(y + 10))
            self.toggles.append(dict(opens=opens, how='click'))
        else:
            self.ui.ax('press-label', prefix)
            self.toggles.append(dict(opens=opens, how='press', line=(x, y), chat=chat))
        wait_for('the line to open' if opens else 'the line to close',
                 lambda: self.line_is_open() == opens, timeout=20, interval=0.5)
        time.sleep(0.5)


def run_check(run):
    run.boot()
    run.seed_policy()
    run.open_coordinator()
    run.step('the coordinator runs', status=run.coordinator())
    task = run.create_task(TITLE, status='working')

    # 1. The task's agent sends a Markdown message with a block of cards.
    body = '\n'.join([
        'Both are on `main`.',
        '',
        f'- **#604** merged at `{HIDDEN}` (head `9231f42c1`).',
        '- **#608** merged at `f777a97f2` (head `c3d026dbb`).',
        '',
        'This is a status note for a display check. No action is needed.',
        '',
        '```toastty-cards',
        json.dumps(dict(cards=[dict(id='from-task', task=task.id, kind='note', text='A task wrote this block.')])),
        '```',
    ])
    sent = run.send_as(task, body)
    run.check('the task\'s coordinator send is accepted', sent.get('delivery') in ('sent', 'queued', 'sentUnconfirmed')
              or sent != {}, sent, required=False)
    turns = run.new_turns(wake=False)
    run.step('the task sent its message', result=sent, said=run.said(turns)[-800:])

    ui = run.ui
    _, trust = ui.ax('status')
    require('trusted=true' in trust and 'locked=false' in trust,
            f'BLOCKED: the chat needs Accessibility and an unlocked screen: {trust}')
    run.cli('coordinator', 'open')
    ui.activate()
    ui.dismiss_notice()
    wait_for('the task\'s line', lambda: ui.has_label(LINE), timeout=60)
    chat = ui.chat()
    run.check('the task\'s message is one line with its sender, first line and time', ui.has_label(LINE), chat[-1500:])
    run.check_closed('the closed line shows none of the message\'s other lines')
    run.check('no line of Toastty\'s first line shows', '[Toastty] From' not in chat, chat[-1500:])
    run.capture('sender-line-full-view-closed')

    # 2. A click opens the message in place, as Markdown; a second closes it.
    run.toggle_line(SENDER, opens=True)
    chat = ui.chat()
    run.check('a click opens the whole message', run.line_is_open() and 'f777a97f2' in chat, chat[-2000:])
    # The coordinator's own answer keeps its marks in Accessibility: look
    # only at the sender's words.
    run.check('the open message is Markdown: no marks show',
              f'#604 merged at {HIDDEN} (head 9231f42c1).' in chat and '**#604**' not in chat, chat[-2000:])
    run.check('the sender\'s block of cards stays text: no card', '"kind"' in chat
              and not ui.exists('toastty-card-from-task-note') and not ui.exists('toastty-card-from-task'), chat[-2000:])
    run.check('the open line leaves out the message\'s first line', run.open_line_is_short(), chat[-2000:])
    run.capture('sender-line-full-view-open')
    run.toggle_line(SENDER, opens=False)
    run.check('a second click closes the message', not run.line_is_open(), ui.chat()[-1500:])
    run.step('the full view drew the task\'s line, which opened and closed')

    # 3. A terminal command's message that imitates a Toastty line.
    imitation = 'Toastty · 2 updates · 12:40 PM\n\nThis line only imitates a digest. No action is needed.'
    run.send_as(None, imitation)
    run.new_turns(wake=False)
    terminal_line = 'From a terminal command · Toastty · 2 updates · 12:40 PM · '
    wait_for('the terminal command\'s line', lambda: ui.has_label(terminal_line), timeout=60)
    run.check('a terminal command\'s message draws as its sender\'s line', ui.has_label(terminal_line), ui.chat()[-1500:])
    run.check('the imitation does not draw as a Toastty line', not ui.has_label('Toastty · 2 updates · 12:40 PM'),
              ui.chat()[-1500:])
    run.capture('terminal-command-line')
    run.step('the terminal command\'s message drew as its own line')

    # 4. The dock beside the task's space draws the same line.
    run.instance.request('app_control.run_action', dict(id='workspace.select', args=dict(workspaceID=task.space)))
    wait_for('the task\'s space', lambda: run.selected_workspace() == task.space, timeout=20)
    ui.activate()
    if not ui.exists('coordinator.dock'):
        ui.ax('key', 'cmd-shift-k')
    wait_for('the chat in the dock', lambda: ui.exists('coordinator.dock'), timeout=20)
    wait_for('the task\'s line in the dock', lambda: ui.has_label(LINE), timeout=30)
    time.sleep(0.6)
    run.check('the dock draws the task\'s line', ui.has_label(LINE), ui.chat()[-1500:])
    run.check_closed('the dock\'s line is closed and shows none of the message\'s other lines')
    run.capture('sender-line-dock-closed')
    run.toggle_line(SENDER, opens=True)
    run.check('a click in the dock opens the message', run.line_is_open(), ui.chat()[-1500:])
    run.check('the dock\'s open line leaves out the message\'s first line', run.open_line_is_short(), ui.chat()[-1500:])
    run.capture('sender-line-dock-open')
    run.toggle_line(SENDER, opens=False)
    run.step('the dock drew the task\'s line, which opened and closed')

    # 5. A relaunch draws the same closed line, which opens.
    skill.coordinator_check.wait_for_layout(run.runtime_home, '"isCoordinator"')
    time.sleep(3)
    run.instance.kill()
    run.start_instance()
    wait_for('the coordinator after the relaunch', lambda: run.coordinator().get('sessionID'), timeout=120)
    run.status(task, 'working')
    run.cli('coordinator', 'open')
    run.ui.activate()
    run.ui.dismiss_notice()
    wait_for('the task\'s line after the relaunch', lambda: run.ui.has_label(LINE), timeout=120)
    run.check_closed('after a relaunch the task\'s line is closed')
    run.capture('sender-line-relaunch-closed')
    run.toggle_line(SENDER, opens=True)
    run.check('after a relaunch the line opens to the message', run.line_is_open(), run.ui.chat()[-1500:])
    run.capture('sender-line-relaunch-open')
    run.step('the relaunch drew the same line')
    run.step('how the line was toggled', toggles=run.toggles)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--model', default='claude-opus-5-5', help='the [coordinator] model; empty for the profile default')
    parser.add_argument('--effort', default='high', help='the [coordinator] effort; empty for the profile default')
    parser.add_argument('--permission-mode', dest='permission_mode', default='default',
                        help="the coordinator's Claude permission mode, as the skill check passes it")
    parser.add_argument('--gui-session', action='store_true',
                        help='rerun through Terminal in the GUI session, where the Claude login is readable')
    options = parser.parse_args()
    options.direct_session = False
    if options.gui_session:
        quick.run_in_gui_session([argument for argument in sys.argv[1:] if argument != '--gui-session'],
                                 name=NAME, script=__file__)

    bundle = Path(os.environ['TOASTTY_APP_BUNDLE'])
    artifacts = Path(os.environ['TOASTTY_ARTIFACTS_DIR']) / NAME
    artifacts.mkdir(parents=True, exist_ok=True)
    host = {key: value for key, value in os.environ.items()
            if not key.startswith('TOASTTY_') and key not in ('CLAUDECODE', 'CLAUDE_CODE_ENTRYPOINT', 'CLAUDE_CODE_SSE_PORT')}
    claude = shutil.which('claude') or str(Path.home() / '.local/bin/claude')
    require(Path(claude).is_file(), 'Claude CLI is not installed; install and authenticate it on the remote host')
    version = subprocess.check_output([claude, '--version'], text=True, timeout=30, env=host).strip()
    auth = subprocess.run([claude, '--safe-mode', '--setting-sources', '', 'auth', 'status', '--json'],
                          capture_output=True, text=True, timeout=30, env=host)
    require(auth.returncode == 0 and json.loads(auth.stdout).get('loggedIn'),
            'Claude CLI needs an interactive login on the remote host; add --gui-session over SSH')
    say('plan', json.dumps(dict(claude=version, model=options.model, effort=options.effort)))

    run = Run(options, artifacts, bundle, claude)
    failure = None
    try:
        skill.steer.set_directory_trust(run.folder, True)
        run_check(run)
    except Exception as error:  # noqa: BLE001 - always keep the evidence
        failure = f'{error!r}\n{traceback.format_exc()[-3000:]}'
        say('STOPPED', failure)
        try:
            run.capture('failure')
            run.notes.append(dict(chatAtFailure=run.ui.chat()[-3000:] if run.ui else ''))
        except Exception:  # noqa: BLE001 - the first error matters
            pass
    passed = review.finish(run, failure)
    skill.steer.set_directory_trust(run.folder, False)
    for check in run.checks:
        say('check', 'PASS' if check['passed'] else ('FAIL' if check['required'] else 'note'), check['check'])
    say('passed' if passed else 'FAILED')
    raise SystemExit(0 if passed else 1)


if __name__ == '__main__':
    main()
