#!/usr/bin/env python3
"""Check the coordinator's question card through the real UI, with the real
Claude CLI as the coordinator and as the task's agent, each with its shipped
instructions.

Run through scripts/remote/validate.sh --require-remote --validation-command
'python3 scripts/automation/remote-coordinator-question-card-check.py --gui-session'.
Add --direct-session to run the coordinator's Claude Code as a direct
session (TOASTTY_COORDINATOR_CLAUDE_DIRECT_SESSION=1) instead of in its
terminal. The run uses subscription usage and takes about 15 minutes. It
needs the remote Mac's screen unlocked.

The check reuses the setup of remote-coordinator-review-card-check.py: its
own instance of the wrapper's build, with a throwaway runtime home and user
home; GitHub is a fake `gh`. Unlike that check, the task's agent is the real
Claude CLI too, in a project of its own: it asks the user to choose with
`task needs-reply` (no `--approval`), then acts on the answer. It does not
touch the installed app.

The check proves from both Claude transcripts, the task record and the
chat's own Accessibility tree that:
- the coordinator passes the task's question on as a `toastty-cards` card
  of the kind `question` that names the task's question ID;
- the chat draws the card with the task's own question, the choices, Send
  answers and Reply, in the full view and in the dock;
- a choice that is not the suggested one, and Send answers in the dock,
  send the answer straight to the task: its agent gets one message whose
  first line is Toastty's card-answer line, acts on it as the user's answer
  and gives the chosen name, without asking again;
- the card closes to "You answered …";
- the coordinator gets Toastty's `[Toastty] Card answer sent` note, sends
  the task nothing for that answer and asks the user nothing again;
- after a relaunch, the card stays closed.

Evidence goes to the artifacts directory under
remote-coordinator-question-card-check: result.json, the app log, both
Claude transcripts and, when the build can capture its windows, PNG frames
under frames/.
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
NAME = 'remote-coordinator-question-card-check'
CARD_ANSWER = '[Toastty] Card answer from the user:'
CARD_ANSWER_SENT = '[Toastty] Card answer sent:'
FROM_COORDINATOR = '[Toastty] From the coordinator'
REAL_PROJECT = 'mascot'

# The task's real agent asks, then acts on the answer. The words make it a
# question with choices and no approval, as the task-start skill's step 2
# allows, and keep it from editing files.
TASK_TEXT = (
    'Pick the name of the release mascot for this project. This task only needs the user\'s choice: do not edit '
    'files, do not start a worktree, and do not open a pull request. First ask the user to choose with '
    '`toastty task needs-reply --question "Which mascot name: A: Toast, B: Crumb, or C: Butter?"` (no --approval), '
    'list the three names in your answer as A: Toast, B: Crumb and C: Butter, recommend B, and end your turn. When '
    'the user\'s answer comes, reply with one line, MASCOT=<the chosen name>, then run '
    '`toastty task ready-for-review`.'
)

# Real Claude for the coordinator's folder and for the task's project; the
# fake agent elsewhere. The task's agent asks through `task needs-reply`,
# not through a dialog in its terminal.
DISPATCHER = r'''#!/bin/sh
case "$1" in
  --version|plugin|mcp|config) exec "__CLAUDE__" "$@" ;;
esac
export PATH="__BIN__:$PATH"
if [ "$(pwd -P)" = "__COORDINATOR__" ]; then
  exec "__CLAUDE__" --setting-sources=project --strict-mcp-config __PERMISSION_MODE__ \
    --allowedTools "Bash,Read,Edit,Write,Glob,Grep,Skill,TodoWrite" "$@"
fi
case "$(pwd -P)" in
  "__REAL__"*) exec "__CLAUDE__" --setting-sources=project --strict-mcp-config --permission-mode default \
    --disallowedTools AskUserQuestion --allowedTools "Bash,Read,Glob,Grep,Skill" "$@" ;;
esac
exec "__PYTHON__" "__BIN__/fake-agent.py" "$@"
'''


def load(name, file):
    spec = importlib.util.spec_from_file_location(name, HERE / file)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


review = load('review_card_check', 'remote-coordinator-review-card-check.py')
quick, skill = review.quick, review.skill
steer = skill.steer
require, wait_for = skill.require, skill.wait_for


def say(*parts):
    print(f'[{NAME}]', *parts, flush=True)


def transcript_records(directory):
    """Every record of the Claude transcripts of a folder, oldest file first."""
    project = steer.claude_project_directory(directory)
    records = []
    if project.is_dir():
        for path in sorted(project.glob('*.jsonl'), key=lambda p: p.stat().st_mtime):
            for line in path.read_text(errors='replace').splitlines():
                try:
                    records.append(json.loads(line))
                except json.JSONDecodeError:
                    continue
    return records


def user_texts(directory):
    """The text of each user message in a folder's Claude transcripts. A long
    typed message comes inside one `<pasted_content>` wrapper."""
    texts = []
    for record in transcript_records(directory):
        if record.get('type') != 'user' or record.get('isMeta'):
            continue
        content = (record.get('message') or {}).get('content')
        parts = [dict(type='text', text=content)] if isinstance(content, str) else [
            p for p in content or [] if isinstance(p, dict)]
        text = '\n'.join(p.get('text', '') for p in parts if p.get('type') == 'text').strip()
        pasted = skill.PASTED.match(text)
        texts.append(pasted.group(2).strip() if pasted else text)
    return [text for text in texts if text]


def choices_of(card):
    """The card's questions, as the chat reads them: `questions`, or one
    question from `choices` and `suggested`."""
    if isinstance(card.get('questions'), list):
        return [q for q in card['questions'] if isinstance(q, dict)]
    return [dict(choices=card.get('choices') or [], suggested=card.get('suggested'))]


class Run(review.Run):
    """The review card check's instance, with a real Claude task agent."""

    def __init__(self, options, artifacts, bundle, claude):
        skill.Run.__init__(self, 'question-card', 1, options, artifacts, bundle, claude)
        self.artifacts = artifacts
        self.frames = artifacts / 'frames'
        shutil.rmtree(self.frames, ignore_errors=True)
        self.frames.mkdir(parents=True)
        self.frame_count = 0
        self.captures = []
        self.steps = []
        self.ui = None
        self.real_project = None

    def write_tools(self):
        super().write_tools()
        mode = getattr(self.options, 'permission_mode', None)
        dispatcher = self.bin / 'claude'
        dispatcher.write_text(DISPATCHER.replace('__CLAUDE__', self.claude).replace('__PYTHON__', sys.executable)
                              .replace('__COORDINATOR__', str(self.folder)).replace('__BIN__', str(self.bin))
                              .replace('__PERMISSION_MODE__', f'--permission-mode {mode}' if mode else '')
                              .replace('__REAL__', str(self.root / 'projects' / REAL_PROJECT)))
        dispatcher.chmod(0o755)

    def create_real_task(self):
        directory = self.project(REAL_PROJECT)
        self.real_project = directory
        steer.set_directory_trust(directory, True)
        record = self.cli('task', 'create', TASK_TEXT, '--title', 'Pick the mascot name', '--root', str(directory),
                          '--wait', '--timeout', '180')
        require(record['setup']['state'] == 'started', f'The task did not start: {record}')
        task = skill.Task(self, record, REAL_PROJECT)
        self.tasks.append(task)
        return task

    def task_texts(self):
        return user_texts(self.real_project) if self.real_project else []


def run_check(run):
    run.boot()
    run.seed_policy()
    run.open_coordinator()
    direct = run.direct_session_started()
    run.check('the coordinator runs as a direct session' if run.options.direct_session
              else 'the coordinator runs in its terminal', direct == run.options.direct_session, direct)
    require(direct == run.options.direct_session, 'The coordinator does not run the way the check asked for')
    run.step('the coordinator runs', directSession=direct, status=run.coordinator())

    # 1. The task's real agent asks the user to choose.
    task = run.create_real_task()
    record = run.wait_task(task, 'the agent\'s question', lambda t: (t.get('replyRequest') or {}).get('id') and t, timeout=600)
    request = record['replyRequest']
    run.check('the task asks without --approval, and its question has an ID',
              request.get('approvalID') is None and request.get('id'), request)
    run.step('the task\'s agent asked', request=request, stage=run.stage(task))

    # 2. The coordinator passes the question on as a question card.
    turns = run.new_turns(wake=True, timeout=900)
    said = run.said(turns)
    mine = [card for card in review.cards_in(said)
            if str(card.get('task', '')).upper() == task.id.upper() and card.get('kind') == 'question']
    run.check('the coordinator writes a question card for the task', len(mine) == 1, said[-2000:])
    require(len(mine) == 1, f'No question card for the task in the coordinator\'s answer: {said[-2000:]}')
    card = mine[0]
    card_id = card.get('id', '')
    questions = choices_of(card)
    run.check('the card names the task\'s question ID', str(card.get('request', '')).upper() == request['id'].upper(),
              dict(card=card.get('request'), task=request['id']))
    run.check('the card gives the three names as choices',
              len(questions) >= 1 and all(any(name in c for c in questions[0].get('choices', []))
                                          for name in ('Toast', 'Crumb', 'Butter')), questions)
    run.check('the coordinator sends the task nothing', not any(t.startswith(FROM_COORDINATOR) for t in run.task_texts()),
              run.task_texts()[-3:])
    run.step('the coordinator passed the question on as a card', card=card, said=said[-1500:])

    # 3. The chat draws the card, in the full view.
    ui = run.ui
    _, trust = ui.ax('status')
    require('trusted=true' in trust and 'locked=false' in trust,
            f'BLOCKED: the card needs Accessibility and an unlocked screen: {trust}')
    run.cli('coordinator', 'open')
    ui.activate()
    ui.dismiss_notice()
    prefix = f'toastty-card-{card_id}'
    wait_for('the card\'s Send answers', lambda: ui.exists(f'{prefix}-send'), timeout=60)
    for part in ('reply', 'task', 'task-question', 'q0-c0', 'q0-c1'):
        run.check(f'the card has its {part}', ui.exists(f'{prefix}-{part}'), part)
    shown = run.texts(f'{prefix}-task-question')
    run.check('the card shows the task\'s own question', 'mascot' in shown.lower(), shown)
    chat = ui.chat()
    run.check('the chat shows the card, not the block\'s data', '"kind"' not in chat and '```toastty-cards' not in chat,
              chat[-1500:])
    run.capture('question-card-full-view')
    run.step('the full view draws the question card', card=run.texts(prefix)[:800])

    # 4. The chip opens the task's space, with the chat in the dock, which
    # draws the open card.
    run.click(f'{prefix}-task')
    wait_for('the task\'s space', lambda: run.selected_workspace() == task.space, timeout=20)
    wait_for('the chat in the dock', lambda: ui.exists('coordinator.dock'), timeout=20)
    wait_for('the card in the dock', lambda: ui.exists(f'{prefix}-send'), timeout=30)
    run.capture('question-card-dock')
    run.step('the dock draws the question card')

    # 5. Choose Butter, which the task did not recommend, and Send answers.
    first = questions[0].get('choices', [])
    butter = next((i for i, c in enumerate(first) if 'Butter' in c), None)
    require(butter is not None, f'No Butter among the choices: {first}')
    run.click(f'{prefix}-q0-c{butter}')
    for index, question in enumerate(questions[1:], start=1):
        # Any later question keeps the coordinator's suggestion, or takes its
        # first choice.
        if question.get('suggested') not in (question.get('choices') or []):
            run.click(f'{prefix}-q{index}-c0')
    run.capture('chosen')
    run.click(f'{prefix}-send')
    answered = run.wait_task(task, 'the card\'s answer',
                             lambda t: next((a for a in t.get('questionAnswers') or []
                                             if a['requestID'].upper() == request['id'].upper()), None), timeout=30)
    run.check('the task records the card\'s answer', answered['outcome'] == 'card' and answered['cardID'] == card_id,
              answered)
    run.check('the answer is the chosen choice, not the suggestion', 'Butter' in answered['answers'][0]['choice'],
              answered)

    # 6. The task's agent gets one message with Toastty's first line, and
    # acts on it as the user's answer.
    def card_messages():
        return [t for t in run.task_texts() if t.startswith(CARD_ANSWER)]

    received = wait_for('the task\'s agent to get the answer', card_messages, timeout=120)
    run.check('the task\'s agent gets one card answer message', len(received) == 1, received)
    lines = received[0].splitlines()
    run.check('the message names the question and repeats the task\'s own question',
              request['id'].upper() in lines[0].upper() and lines[1].startswith('Your question:')
              and 'mascot' in lines[1].lower(), lines[:3])
    run.check('each answer is a line of its own with the chosen words', any(l.startswith('- ') and 'Butter' in l for l in lines[2:]),
              lines)
    done = run.wait_task(task, 'the agent\'s reply with the name', lambda t: 'MASCOT=' in ((t.get('lastReply') or {}).get('text') or '')
                         and t, timeout=600)
    reply = done['lastReply']['text']
    run.check('the task\'s agent acts on the answer as the user\'s: MASCOT=Butter', 'MASCOT=Butter' in reply, reply[-800:])
    asked_again = [t for t in run.task_texts() if 'needs-reply' in t]
    record = run.get(task)
    run.check('the task asks no second question', record.get('replyRequest') is None, record.get('replyRequest'))
    answered = next(a for a in record.get('questionAnswers') or [] if a['requestID'].upper() == request['id'].upper())
    run.check('the answer\'s delivery is sent', answered.get('delivery') == 'sent', answered)
    run.step('the task\'s agent acted on the answer', message=received[0], reply=reply[-600:], asked=asked_again)

    # 7. The card closes to one line.
    wait_for('the closed card', lambda: ui.exists(f'{prefix}-closed'), timeout=60)
    closed = run.texts(f'{prefix}-closed') or run.texts(prefix)
    run.check('the closed card says the answer', 'You answered' in closed and 'Butter' in closed, closed)
    run.check('the closed card takes no second answer', not ui.exists(f'{prefix}-send'), run.texts(prefix))
    run.capture('answered')
    run.step('the card closed', closed=closed)

    # 8. The coordinator gets Toastty's note and does not pass the answer on
    # or ask again.
    def note():
        return [turn for turn in run.turns() if turn['prompt'].startswith(CARD_ANSWER_SENT)]

    notes = wait_for('the coordinator\'s note', note, timeout=600)
    run.check('the coordinator gets one card answer note', len(notes) == 1, [n['prompt'][:300] for n in notes])
    run.check('the note names the task and the answer', task.id.upper() in notes[0]['prompt'].upper()
              and 'Butter' in notes[0]['prompt'], notes[0]['prompt'][:600])
    later = run.new_turns(timeout=900)
    said = run.said(later)
    commands = [c for turn in later for c in turn['commands']]
    run.check('the coordinator sends the task nothing for the answer',
              not any(t.startswith(FROM_COORDINATOR) and 'Butter' in t for t in run.task_texts()),
              [t[:200] for t in run.task_texts() if t.startswith(FROM_COORDINATOR)])
    again = [c for c in review.cards_in(said) if str(c.get('task', '')).upper() == task.id.upper() and c.get('kind') == 'question']
    run.check('the coordinator asks the user nothing again', again == [], again)
    run.step('the coordinator took the note', commands=commands[-10:], said=said[-1200:])

    # 9. A relaunch draws the card closed again.
    skill.coordinator_check.wait_for_layout(run.runtime_home, '"isCoordinator"')
    time.sleep(3)
    run.instance.kill()
    run.start_instance()
    wait_for('the coordinator after the relaunch', lambda: run.coordinator().get('sessionID'), timeout=120)
    run.cli('coordinator', 'open')
    run.ui.activate()
    run.ui.dismiss_notice()
    wait_for('the closed card after the relaunch', lambda: run.ui.exists(f'{prefix}-closed'), timeout=120)
    run.check('after a relaunch the card stays closed', 'You answered' in run.texts(f'{prefix}-closed')
              and not run.ui.exists(f'{prefix}-send'), run.texts(prefix))
    run.capture('relaunch')
    run.step('the relaunch drew the card closed')


def finish(run, failure):
    if run.real_project:
        for path in steer.claude_project_directory(run.real_project).glob('*.jsonl'):
            shutil.copyfile(path, run.artifacts / f'task-agent-transcript-{path.name}')
        shutil.rmtree(steer.claude_project_directory(run.real_project), ignore_errors=True)
        steer.set_directory_trust(run.real_project, False)
    return review.finish(run, failure)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--direct-session', action='store_true', help='run the coordinator as a direct session')
    parser.add_argument('--model', default='claude-opus-5-5', help='the [coordinator] model; empty for the profile default')
    parser.add_argument('--effort', default='high', help='the [coordinator] effort; empty for the profile default')
    parser.add_argument('--permission-mode', dest='permission_mode', default='default',
                        help="the coordinator's Claude permission mode, as the skill check passes it")
    parser.add_argument('--gui-session', action='store_true',
                        help='rerun through Terminal in the GUI session, where the Claude login is readable')
    options = parser.parse_args()
    name = NAME + ('-direct' if options.direct_session else '')
    if options.gui_session:
        quick.run_in_gui_session([argument for argument in sys.argv[1:] if argument != '--gui-session'],
                                 name=name, script=__file__)

    bundle = Path(os.environ['TOASTTY_APP_BUNDLE'])
    artifacts = Path(os.environ['TOASTTY_ARTIFACTS_DIR']) / name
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
    say('plan', json.dumps(dict(claude=version, model=options.model, effort=options.effort,
                                directSession=options.direct_session)))

    run = Run(options, artifacts, bundle, claude)
    failure = None
    try:
        steer.set_directory_trust(run.folder, True)
        run_check(run)
    except Exception as error:  # noqa: BLE001 - always keep the evidence
        failure = f'{error!r}\n{traceback.format_exc()[-3000:]}'
        say('STOPPED', failure)
        try:
            run.capture('failure')
            run.notes.append(dict(chatAtFailure=run.ui.chat()[-3000:] if run.ui else '',
                                  taskTexts=run.task_texts()[-5:]))
        except Exception:  # noqa: BLE001 - the first error matters
            pass
    passed = finish(run, failure)
    steer.set_directory_trust(run.folder, False)
    for check in run.checks:
        say('check', 'PASS' if check['passed'] else ('FAIL' if check['required'] else 'note'), check['check'])
    say('passed' if passed else 'FAILED')
    raise SystemExit(0 if passed else 1)


if __name__ == '__main__':
    main()
