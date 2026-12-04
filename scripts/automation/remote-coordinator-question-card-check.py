#!/usr/bin/env python3
"""Check the coordinator's question card through the real UI, with the real
Claude CLI as the coordinator and as the task's agent, each with its shipped
instructions.

Run through scripts/remote/validate.sh --host mini --validation-command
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
- a choice that is not the suggested one, made in the full view, stays while
  no view shows the chat, and Send answers in the dock sends it straight to
  the task: its agent gets one message whose first line is Toastty's
  card-answer line, acts on it as the user's answer and gives the chosen
  name, without asking again;
- a second task, whose agent asks permission with `--approval`, gets the
  approval card above the message field, next to the open question card,
  and no question card; the approval card's Reply quotes the task and its
  question;
- the card closes to "You answered C · <task>", with the choice's key;
- the coordinator gets Toastty's `[Toastty] Card answer sent` note, which the
  chat shows as "You answered a task's question · <task>", sends the task
  nothing for that answer and asks the user nothing again;
- two tasks whose questions give nothing to choose from get cards without
  choices in one message, with Reply and no Send answer, and rows that say
  "Your words"; Reply on the second card quotes its question, the coordinator
  sends the user's words to that task only, and that card closes;
- another task's card, clicked after Claude's `/clear` started a new
  conversation of its agent, is refused with a note on the card, and
  nothing goes to the task;
- after a relaunch, the card stays closed.

All tasks but the first run the fake agent, which asks with the task's
own session as a real agent does.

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
import re
import shutil
import subprocess
import sys
import time
import traceback
import uuid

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


APPROVAL_QUESTION = '''Remove the worktree `toastty-old-crash`?

I would run `git worktree remove ../toastty-old-crash` and keep its branch.'''

# Nothing to choose from: the user answers in their own words.
NAME_TASKS = (('Name the team newsletter', 'What name should the new team newsletter get?'),
              ('Name the reading group', 'What name should the new reading group get?'))
NAME_REPLY = '''{question}

I have no names to offer. Any short name works.'''

# Two short choices: the old card drew such a task question as a toggle.
# The question changes no UI, so the coordinator asks for no mockup first.
STALE_REPLY = '''Should the test fixture file keep its old name, `fixtures.json`? Yes or No?

I suggest Yes: no caller needs a new name, and a rename only moves history.'''


def ask_as_task(run, task, *arguments):
    """The task's own agent runs `task needs-reply`, with its session, as a
    real agent does. Returns the reply request."""
    asked = subprocess.run([str(run.cli_path), '--json', 'task', 'needs-reply', *arguments],
                           env={**run.environment, 'TOASTTY_SESSION_ID': run.session_of(task)},
                           capture_output=True, text=True, timeout=30)
    require(asked.returncode == 0, f'The task could not ask: {asked.stdout} {asked.stderr}')
    return json.loads(asked.stdout)['result']['replyRequest']


def short_choice(choices, chosen):
    """The closed line's word for a choice: its key, such as "C" of
    "C: Butter", when every choice has a different one, else the whole
    choice."""
    keys = [m.group(1) if (m := re.match(r'^([A-Za-z0-9]{1,3}): \S', c)) else None for c in choices]
    if None in keys or len(set(keys)) != len(keys):
        return chosen
    return keys[choices.index(chosen)]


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

    def toggle_row(self, row):
        """Opens or closes a waiting row's card. The row redraws while it is
        pressed, and macOS can then report an error for a press that worked:
        the caller checks the card."""
        self.ui.activate()
        self.ui.ax('press', row, check=False)
        time.sleep(0.6)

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
    run.check('the card\'s text is short labeled bullets, as Card text asks', not review.card_text_problems(card.get('text', '')),
              dict(problems=review.card_text_problems(card.get('text', '')), text=card.get('text')))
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
    run.check('the card shows each labeled line, with no Show all',
              not review.card_labels_shown(card.get('text', ''), run.texts(prefix)) and not ui.exists(f'{prefix}-show-all'),
              dict(missing=review.card_labels_shown(card.get('text', ''), run.texts(prefix)), card=run.texts(prefix)[:800]))
    chat = ui.chat()
    run.check('the chat shows the card, not the block\'s data', '"kind"' not in chat and '```toastty-cards' not in chat,
              chat[-1500:])
    run.capture('question-card-full-view')
    run.step('the full view draws the question card', card=run.texts(prefix)[:800])

    # 3b. A second task asks permission: the approval card above the field,
    # with Reply, next to the open question card, and no question card.
    approval = run.create_task('Remove old crash worktrees', status='working')
    run.reply(approval, 'The worktree toastty-old-crash is stale. May I remove it?')
    approval_request = ask_as_task(run, approval, '--approval', '--question', APPROVAL_QUESTION)
    run.status(approval, 'idle')
    said = run.said(run.new_turns(wake=True, timeout=900))
    run.check('the coordinator writes no question card for an approval',
              not any(str(c.get('task', '')).upper() == approval.id.upper() and c.get('kind') == 'question'
                      for c in review.cards_in(said)), said[-1500:])
    approval_row = f'toastty-waiting-row-request-{approval.id.upper()}'
    wait_for('the approval\'s row above the field', lambda: ui.exists(approval_row), timeout=60)
    run.toggle_row(approval_row)
    wait_for('the approval card', lambda: ui.exists('coordinator.task-approval.reply'), timeout=60)
    run.check('the approval card has Approve, Decline and Reply',
              all(ui.exists(f'coordinator.task-approval.{b}') for b in ('approve', 'decline', 'reply')))
    run.check('the question card is still open next to it', ui.exists(f'{prefix}-send'))
    run.capture('question-card-and-approval-card')
    run.click('coordinator.task-approval.reply')
    wait_for('the reply bar', lambda: ui.exists('coordinator.chat.reply'), timeout=15)
    excerpt = run.texts('coordinator.chat.reply')
    run.check('Reply on the approval card quotes the task and its question',
              'Remove old crash worktrees asks:' in excerpt and 'toastty-old-crash' in excerpt, excerpt)
    run.capture('approval-reply')
    run.click('coordinator.chat.reply.remove')
    wait_for('the reply bar to go', lambda: not ui.exists('coordinator.chat.reply'), timeout=15)
    run.toggle_row(approval_row)
    wait_for('the approval card to close', lambda: not ui.exists('coordinator.task-approval.reply'), timeout=15)
    run.step('the approval is a row above the field, which opens its card with Reply', approvalID=approval_request.get('approvalID'),
             excerpt=excerpt)

    # 4. The user chooses Butter, which the task did not recommend, in the
    # full view. Then no view shows the chat, and with no paired device
    # Toastty drops what it read of the conversation. The dock reads it again
    # and keeps the choice.
    first = questions[0].get('choices', [])
    butter = next((i for i, c in enumerate(first) if 'Butter' in c), None)
    require(butter is not None, f'No Butter among the choices: {first}')
    run.press(f'{prefix}-q0-c{butter}')
    run.capture('chosen')
    other = run.workspaces[0]['workspaceID']
    run.select_workspace(other)
    if ui.exists('coordinator.dock'):
        run.press('titlebar.toggle.coordinator-dock')
    wait_for('no view of the chat', lambda: not ui.exists('toastty-mobile-transcript'), timeout=20)
    time.sleep(3)
    run.show_in_dock(other)
    wait_for('the card in the dock', lambda: ui.exists(f'{prefix}-send'), timeout=60)
    run.capture('the-choice-after-the-chat-was-closed')

    # The chip opens the task's space, with the chat in the dock, which
    # draws the open card.
    run.press(f'{prefix}-task')
    wait_for('the task\'s space', lambda: run.selected_workspace() == task.space, timeout=20)
    wait_for('the chat in the dock', lambda: ui.exists('coordinator.dock'), timeout=20)
    wait_for('the card in the dock', lambda: ui.exists(f'{prefix}-send'), timeout=30)
    run.capture('question-card-dock')
    run.step('the dock draws the question card')

    # 5. Send answers sends the choice that the user made in the full view.
    for index, question in enumerate(questions[1:], start=1):
        # Any later question keeps the coordinator's suggestion, or takes its
        # first choice.
        if question.get('suggested') not in (question.get('choices') or []):
            run.click(f'{prefix}-q{index}-c0')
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
    expected = f'You answered {short_choice(first, first[butter])}'
    run.check(f'the closed card says {expected!r}', closed.strip() == expected, closed)
    line = run.texts(prefix)
    run.check('the closed line names the task, with no "sent to"', 'Pick the mascot name' in line and 'sent to' not in line,
              line[:400])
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
    wait_for('the note\'s line in the chat', lambda: "You answered a task's question" in ui.chat(), timeout=60)
    chat = ui.chat()
    run.check('the chat shows the note as one line that names the task',
              "You answered a task's question · Pick the mascot name" in chat, chat[-1500:])
    run.capture('coordinator-note')
    run.step('the coordinator took the note', commands=commands[-10:], said=said[-1200:])

    # 8a. Two questions that the user answers in their own words: cards without
    # choices, in one message. The user replies to the second one's card, and
    # the coordinator tells that task.
    named = []
    for title, question in NAME_TASKS:
        task_ = run.create_task(title, status='working')
        run.reply(task_, NAME_REPLY.format(question=question))
        named.append((task_, question, ask_as_task(run, task_, '--question', question)))
    for task_, _, _ in named:
        run.status(task_, 'idle')

    def own_words_cards(text):
        """The message's newest card for each of the two tasks."""
        return {str(c.get('task', '')).upper(): c for c in review.cards_in(text) if c.get('kind') == 'question'
                and str(c.get('task', '')).upper() in {t.id.upper() for t, _, _ in named}}

    messages = []
    deadline = time.time() + 900
    while len({k for m in messages for k in own_words_cards(m)}) < 2 and time.time() < deadline:
        messages += [run.said([turn]) for turn in run.new_turns(timeout=900)]
    cards = {k: c for m in messages for k, c in own_words_cards(m).items()}
    run.check('the coordinator writes a question card for each own-words question', len(cards) == 2, messages)
    require(len(cards) == 2, f'No question card for both naming tasks: {messages}')
    for task_, _, request_ in named:
        card_ = cards[task_.id.upper()]
        run.check(f'the card of {task_.title} names its question and gives no choices',
                  str(card_.get('request', '')).upper() == request_['id'].upper()
                  and not card_.get('choices') and not card_.get('questions'), card_)
    together = [m for m in messages if len(own_words_cards(m)) == 2]
    if not together:
        # Toastty can report the two questions in two wakes.
        run.ui.activate()
        run.cli('coordinator', 'open')
        run.wait_idle()
        ui.send_in_chat('Show me both open naming questions again, as cards in one message.')
        together = [m for m in [run.said(run.new_turns(wake=False, timeout=900))] if len(own_words_cards(m)) == 2]
        run.check('one message holds both cards', bool(together))
        require(together, 'The coordinator did not show both cards in one message')
    cards = own_words_cards(together[-1])
    second, second_question, _ = named[1]
    first_named = named[0][0]
    named_card = cards[second.id.upper()]
    named_prefix = f'toastty-card-{named_card["id"]}'
    named_row = f'toastty-waiting-row-{named_card["id"]}'
    run.cli('coordinator', 'open')
    ui.activate()
    wait_for('the own-words card\'s Reply', lambda: ui.exists(f'{named_prefix}-reply'), timeout=60)
    run.check('the own-words card shows the task\'s own question', second_question in run.texts(f'{named_prefix}-task-question'),
              run.texts(named_prefix)[:800])
    run.check('the own-words card has no Send answer', not ui.exists(f'{named_prefix}-send'))
    run.check('its row says "Your words"', 'Your words' in run.texts(named_row), run.texts(named_row))
    run.capture('own-words-cards')
    run.toggle_row(named_row)
    wait_for('the row\'s card', lambda: ui.exists('toastty-waiting-card-open'), timeout=20)
    run.capture('own-words-card-from-its-row')
    ui.ax('click-in', 'toastty-waiting-card-open', 'Reply')
    wait_for('the reply bar', lambda: ui.exists('coordinator.chat.reply'), timeout=15)
    excerpt = run.texts('coordinator.chat.reply')
    run.check('Reply quotes the second task and its question', f'{second.title} asks: {second_question}' in excerpt
              and first_named.title not in excerpt, excerpt)
    run.capture('own-words-reply')
    ui.send_in_chat('Harbor Lights')
    run.new_turns(timeout=900)
    sent = wait_for('the user\'s words at the task',
                    lambda: [m for m in run.messages(second) if 'Harbor Lights' in m['text']], timeout=120)
    run.check('the coordinator sends the user\'s words to the second task once', len(sent) == 1, sent)
    run.check('the first task gets nothing', not any('Harbor Lights' in m['text'] for m in run.messages(first_named)),
              run.messages(first_named))
    run.status(second, 'working')
    wait_for('the own-words card to close', lambda: ui.exists(f'{named_prefix}-closed'), timeout=60)
    closed_named = run.texts(f'{named_prefix}-closed')
    run.capture('own-words-closed')
    run.step('a question in the user\'s own words', cards=cards, excerpt=excerpt, message=sent[0]['text'], closed=closed_named)

    # 8b. A click for a question of an earlier conversation is refused on
    # the card. Claude's `/clear` starts a new conversation in the same
    # session.
    stale = run.create_task('Fixture file name', status='working')
    run.reply(stale, STALE_REPLY)
    stale_request = ask_as_task(run, stale, '--question', 'Should the test fixture file keep its old name? Yes or No?')
    run.status(stale, 'idle')
    said = run.said(run.new_turns(wake=True, timeout=900))
    stale_cards = [c for c in review.cards_in(said)
                   if str(c.get('task', '')).upper() == stale.id.upper() and c.get('kind') == 'question']
    require(len(stale_cards) == 1, f'No question card for the third task: {said[-2000:]}')
    run.check('the third card names its question',
              str(stale_cards[0].get('request', '')).upper() == str(stale_request.get('id', '')).upper(), stale_cards[0])
    stale_prefix = f'toastty-card-{stale_cards[0]["id"]}'
    run.cli('coordinator', 'open')
    ui.activate()
    wait_for('the third card\'s Send answer', lambda: ui.exists(f'{stale_prefix}-send'), timeout=60)
    def frame(identifier):
        return [int(value) for value in ui.ax('frame', identifier)[1].split()]

    yes, no = frame(f'{stale_prefix}-q0-c0'), frame(f'{stale_prefix}-q0-c1')
    run.check('a yes-or-no task question draws as rows, one under the other, not as a toggle',
              no[1] >= yes[1] + yes[3] - 1 and abs(no[0] - yes[0]) <= 2, dict(yes=yes, no=no))
    session = run.session_of(stale)
    start = run.agent_start(session)
    cleared = subprocess.run(
        [str(run.cli_path), 'session', 'ingest-agent-event', '--source', 'claude-hooks', '--session', session,
         '--panel', start['panel']],
        input=json.dumps(dict(hook_event_name='SessionStart', source='clear', session_id=str(uuid.uuid4()),
                              transcript_path=start['transcript'], cwd=start['cwd'])),
        env=run.environment, capture_output=True, text=True, timeout=30)
    require(cleared.returncode == 0, f'The new conversation did not start: {cleared.stdout} {cleared.stderr}')
    time.sleep(2)
    run.check('the card stays open while the record keeps the question', ui.exists(f'{stale_prefix}-send'),
              run.texts(stale_prefix)[:600])
    run.click(f'{stale_prefix}-send')
    wait_for('the refusal on the card', lambda: ui.exists(f'{stale_prefix}-refusal'), timeout=30)
    refusal = run.texts(f'{stale_prefix}-refusal')
    run.check('the card says why nothing was sent', 'Not sent' in refusal and 'earlier conversation' in refusal, refusal)
    run.check('no alert opens for the refusal', not ui.has_label('Unable to Send Answers'))
    run.check('nothing goes to the task', not [m for m in run.messages(stale) if m['text'].startswith(CARD_ANSWER)],
              run.messages(stale))
    run.check('the task\'s record holds no answer', not run.get(stale).get('questionAnswers'),
              run.get(stale).get('questionAnswers'))
    run.capture('stale-click')
    run.step('a click for an earlier conversation was refused on the card', refusal=refusal)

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
