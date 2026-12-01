#!/usr/bin/env python3
"""Check the coordinator's review card through the real UI, with the real
Claude CLI as the coordinator and its shipped instructions.

Run through scripts/remote/validate.sh --require-remote --validation-command
'python3 scripts/automation/remote-coordinator-review-card-check.py --gui-session'.
Add --direct-session to run the coordinator's Claude Code as a direct
session (TOASTTY_COORDINATOR_CLAUDE_DIRECT_SESSION=1) instead of in its
terminal. The run uses subscription usage and takes about 10 minutes. It
needs the remote Mac's screen unlocked.

The check reuses the setup of remote-coordinator-skill-check.py: its own
instance of the wrapper's build, with a throwaway runtime home and user
home; the coordinator is the real, authenticated Claude CLI; the task's
agent is a fake that records what it reads; GitHub is a fake `gh` that
serves the task's pull request. It does not touch the installed app.

A task gets an open pull request with good proof and goes to review. The
check proves from Claude's transcript, the task record and the chat's own
Accessibility tree that:
- the coordinator brings the task with a valid `toastty-cards` block that
  names the task and the kind `review`;
- the chat draws the block as a card with Merge PR and Reply, and no Open
  PR, and does not show the block's data;
- Reply makes the next message a reply to that message;
- the card's task chip opens the task's space, with the chat in the dock;
- Merge PR in the dock runs the task's merge, as its Merge button does: the
  task's agent gets the merge request, and the card shows the merge under way
  without a second Merge;
- after the pull request merges, the card closes to one line;
- a second task, ready for review with no pull request, comes as a review
  card too, with "No pull request", Complete Task and Reply; Complete Task
  asks first, as the top bar's does, and its Complete Task marks the task
  Done and closes the card to "Done";
- after a relaunch, the chat draws the same closed cards from the saved
  conversation.

With --scenario status, the check proves instead the coordinator's notes,
stopped cards and released card, and the count of the cards that wait:
- a task's agent stops with an error; the coordinator sends one continue
  and says so as a note, which the chat draws as a one-line row;
- the error comes back; the coordinator brings a stopped card, which offers
  Open Terminal, and the count above the message field shows it;
- Open Terminal opens the task's space with the agent's terminal focused,
  and the chat in the dock;
- the agent works again: the card closes to "No longer stopped" and the
  count goes away;
- a release task reports its tag; the coordinator brings a released card
  with a tile for the tag;
- a task's setup fails, the coordinator retries once, it fails again, and
  the coordinator brings a stopped card with Retry Setup; the count shows it;
- after a relaunch, the chat draws the same rows, closed card, released card
  and count;
- Retry Setup on the card runs the task's retry; the setup passes, the card
  closes and the count goes away.

Evidence goes to the artifacts directory under
remote-coordinator-review-card-check (with -status for --scenario status,
and -direct for --direct-session): result.json, the app log, Claude's
transcripts, the task agent's events and, when the build can capture its
windows, PNG frames under frames/.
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

HERE = Path(__file__).resolve().parent
NAME = 'remote-coordinator-review-card-check'
DIRECT_SESSION = 'TOASTTY_COORDINATOR_CLAUDE_DIRECT_SESSION'
CARDS = re.compile(r'```toastty-cards[ \t]*\n(.*?)\n[ \t]*```', re.S)
CARD_ID = re.compile(r'^[A-Za-z0-9._-]{1,64}$')
UUID_FORM = re.compile(r'^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$')


# The report of the task with no pull request: an assessment whose claims
# each have a check, so that the coordinator's review finds good proof.
ASSESSMENT_REPORT = '''<!doctype html><html><head><title>Assessment: export API</title></head><body>
<h1>Assessment: the export API can reuse the task list query</h1>
<p>No code change. Three options weighed; each claim was checked against the real database.{head}</p>
<table><tr><th>Claim</th><th>Check</th><th>Observed</th></tr>
<tr><td>Options weighed</td><td>New query, a view, or the task list query</td><td>The task list query already returns every exported field</td></tr>
<tr><td>No new index needed</td><td>EXPLAIN QUERY PLAN on a copy of the database with 200,000 tasks</td><td>Uses the existing (project, updated_at) index; no table scan</td></tr>
<tr><td>Page size of 500 rows</td><td>Timed pages of 100, 500 and 2,000 rows, 20 runs each</td><td>500 rows: 38 ms median, 2.1 MB; 2,000 rows: 160 ms, 8.4 MB</td></tr></table>
<p>Nothing remains in this task.</p></body></html>
'''


def load(name, file):
    spec = importlib.util.spec_from_file_location(name, HERE / file)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


quick = load('quick_entry_check', 'remote-coordinator-quick-entry-check.py')
skill = quick.skill
steer = skill.steer
require, wait_for = skill.require, skill.wait_for


def say(*parts):
    print(f'[{NAME}]', *parts, flush=True)


def cards_in(text):
    """The cards of each `toastty-cards` block in `text`, as the chat reads
    them: `{"cards": [...]}` or the array alone. A block that is not valid
    JSON gives none."""
    found = []
    for match in CARDS.finditer(text):
        try:
            value = json.loads(match.group(1))
        except json.JSONDecodeError:
            continue
        cards = value.get('cards') if isinstance(value, dict) else value
        if isinstance(cards, list):
            found.extend(card for card in cards if isinstance(card, dict))
    return found


class Run(skill.Run):
    """The skill check's app instance, with the Accessibility driver and,
    for --direct-session, a coordinator that is a direct session."""

    def __init__(self, options, artifacts, bundle, claude):
        super().__init__('review-card', 1, options, artifacts, bundle, claude)
        self.artifacts = artifacts
        self.frames = artifacts / 'frames'
        shutil.rmtree(self.frames, ignore_errors=True)
        self.frames.mkdir(parents=True)
        self.frame_count = 0
        self.captures = []
        self.steps = []
        self.ui = None
        # Projects whose create_hook fails until its marker file exists.
        self.hooks = {}

    def write_config(self):
        super().write_config()
        if not self.hooks:
            return
        config = self.user_home / '.toastty/tasks.toml'
        text = config.read_text()
        for directory, marker in self.hooks.items():
            # A real hook takes a while: a stage that holds less than
            # Toastty's settle time wakes nothing, so an instant failure of
            # the coordinator's retry would never reach it.
            hook = f'test -f {marker} || {{ sleep 6; echo "tuist install: the network is unreachable" >&2; exit 1; }}'
            text += f'\n[workspace.{json.dumps(str(directory))}]\ncreate_hook = {json.dumps(hook)}\n'
        config.write_text(text)

    def failing_project(self, name):
        """A project whose create_hook fails until the returned marker
        exists, as a setup fails while the network is down."""
        directory = self.project(name)
        marker = self.root / f'{name}-network-up'
        self.hooks[directory] = marker
        self.write_config()
        return directory, marker

    def tell_in_chat(self, text):
        """The user's message, typed into the chat's composer: the same for
        a coordinator in its terminal and one that is a direct session."""
        self.wait_idle()
        self.cli('coordinator', 'open')
        self.ui.activate()
        self.ui.send_in_chat(text)
        return self.new_turns(wake=False)

    def card_for(self, task, kind, timeout=600):
        """The coordinator's card of `kind` for `task`, from its turns until
        one has it: Toastty can wake it more than once for one change."""
        deadline = time.time() + timeout
        seen = []
        while time.time() < deadline:
            try:
                turns = self.new_turns(timeout=max(30, int(deadline - time.time())))
            except AssertionError:
                break
            seen.extend(turns)
            mine = [card for card in cards_in(self.said(turns))
                    if str(card.get('task', '')).upper() == task.id.upper() and card.get('kind') == kind]
            if mine:
                return mine[-1], seen
        return None, seen

    def count_text(self):
        return self.texts('toastty-waiting-cards')

    def start_instance(self):
        self.environment['TOASTTY_EVIDENCE_DIR'] = str(self.frames)
        if self.options.direct_session:
            self.environment[DIRECT_SESSION] = '1'
        else:
            self.environment.pop(DIRECT_SESSION, None)
        super().start_instance()
        self.pid = self.instance.process.pid
        self.ui = quick.UI(self.artifacts, self.pid)

    def step(self, name, **facts):
        self.steps.append(dict(step=name, at=time.time(), **facts))
        say('step', name, json.dumps(facts, default=str)[:1500])

    def capture(self, name):
        """A frame of the app's windows, when this build can make one."""
        self.frame_count += 1
        label = f'{self.frame_count:02d}-{name}'
        try:
            response = self.instance.request('automation.capture_screenshot', dict(step=label))
        except Exception as error:  # noqa: BLE001 - a frame is evidence, not a check
            response = dict(ok=False, error=repr(error))
        self.captures.append(dict(step=label, ok=response.get('ok'), path=(response.get('result') or {}).get('path'),
                                  error=None if response.get('ok') else response.get('error')))

    def selected_workspace(self):
        return next((w['workspaceID'] for w in self.instance.query('workspace.list')['workspaces'] if w['isSelected']), None)

    def direct_session_started(self):
        """Whether the app's log says that the coordinator's Claude Code
        runs as a direct session."""
        log = self.runtime_home / 'logs/toastty.log'
        return log.is_file() and 'A direct session takes messages' in log.read_text(errors='replace')

    def texts(self, identifier):
        code, output = self.ui.ax('texts', identifier, check=False)
        return output if code == 0 else ''

    def click(self, identifier):
        self.ui.activate()
        self.ui.ax('click', identifier)
        time.sleep(0.6)


def run_check(run):
    run.boot()
    task = run.create_task('Fix the unread dot', status='working')
    head = f'{0xabc:040x}'
    run.set_pr(task, 22, head=head, body=skill.GOOD_PROOF.format(head=head),
               files=['Sources/App/SidebarView.swift', 'Tests/App/SidebarViewTests.swift'])
    skill.publish_report(run, task, head)
    run.seed_policy()
    run.open_coordinator()
    direct = run.direct_session_started()
    run.check('the coordinator runs as a direct session' if run.options.direct_session
              else 'the coordinator runs in its terminal', direct == run.options.direct_session, direct)
    require(direct == run.options.direct_session, 'The coordinator does not run the way the check asked for')
    run.step('the coordinator runs', directSession=direct, status=run.coordinator())

    # 1. The task goes to review, and the coordinator brings it as a card.
    run.reply(task, 'The pull request is open and the verification report is in the Scratchpad.')
    skill.to_review(run, task)
    turns = run.new_turns(wake=True)
    said = run.said(turns)
    cards = cards_in(said)
    mine = [card for card in cards if str(card.get('task', '')).upper() == task.id.upper()]
    run.check('the coordinator writes one toastty-cards block with a card for the task', len(mine) == 1, said)
    require(len(mine) == 1, f'No review card for the task in the coordinator\'s answer: {said[-2000:]}')
    card = mine[0]
    card_id = card.get('id', '')
    run.check('the card is valid: an ID of one word, the task ID, the kind review and its own text',
              CARD_ID.match(card_id) and UUID_FORM.match(str(card.get('task', ''))) and card.get('kind') == 'review'
              and isinstance(card.get('text'), str) and card['text'].strip(), card)
    run.check('the card\'s text names no pull request number: Toastty reads it from the task',
              '#22' not in card.get('text', '') and 'PR 22' not in card.get('text', ''), card.get('text'), required=False)
    run.check('nothing is sent to the task', run.messages(task) == [], run.messages(task))
    run.step('the coordinator brought the task as a review card', card=card, said=said[-1500:])

    # 2. The chat draws the card.
    ui = run.ui
    _, trust = ui.ax('status')
    require('trusted=true' in trust and 'locked=false' in trust,
            f'BLOCKED: the card needs Accessibility and an unlocked screen: {trust}')
    run.cli('coordinator', 'open')
    ui.activate()
    ui.dismiss_notice()
    prefix = f'toastty-card-{card_id}'
    wait_for('the card\'s Merge', lambda: ui.exists(f'{prefix}-merge'), timeout=60)
    for part in ('reply', 'task'):
        run.check(f'the card has its {part}', ui.exists(f'{prefix}-{part}'), part)
    run.check('the card has no Open PR: its chip opens the task', not ui.exists(f'{prefix}-open-pr'), run.texts(prefix)[:600])
    chat = ui.chat()
    run.check('the chat shows the card, not the block\'s data', '"kind"' not in chat and '```toastty-cards' not in chat,
              chat[-1500:])
    # The card draws the Markdown: compare words, not marks.
    first_words = ' '.join(re.sub(r'[*_`#>\[\]]', '', card['text']).split()[:6])
    run.check('the card shows the coordinator\'s first words',
              first_words in ' '.join(run.texts(prefix).split()), dict(words=first_words, card=run.texts(prefix)[:600]))
    run.check('the card names the pull request from the task', 'PR #22' in run.texts(prefix), run.texts(prefix)[:600])
    run.capture('review-card-full-view')
    run.step('the full view draws the review card', card=run.texts(prefix)[:800])
    # Under the pointer the chip lights up, and the message's Copy shows in
    # the card's corner. A frame shows both; Accessibility does not.
    x, y, width, height = map(float, ui.ax('frame', f'{prefix}-task')[1].split())
    ui.ax('move-at', x + width / 2, y + height / 2)
    time.sleep(0.6)
    run.capture('chip-under-the-pointer')

    # 3. Reply makes the next message a reply to that message.
    run.click(f'{prefix}-reply')
    wait_for('the reply bar', lambda: ui.exists('coordinator.chat.reply'), timeout=15)
    excerpt = run.texts('coordinator.chat.reply')
    run.check('Reply quotes the card\'s message', excerpt.strip() != '', excerpt)
    run.capture('reply')
    run.click('coordinator.chat.reply.remove')
    wait_for('the reply bar to go', lambda: not ui.exists('coordinator.chat.reply'), timeout=15)
    run.step('Reply made the next message a reply to the card\'s message', excerpt=excerpt)

    # 4. The task chip opens the task's space, with the chat in the dock.
    run.click(f'{prefix}-task')
    wait_for('the task\'s space', lambda: run.selected_workspace() == task.space, timeout=20)
    wait_for('the chat in the dock', lambda: ui.exists('coordinator.dock'), timeout=20)
    wait_for('the card in the dock', lambda: ui.exists(f'{prefix}-merge'), timeout=30)
    run.capture('review-card-dock')
    run.step('the chip opened the task\'s space; the dock draws the card')

    # 5. Merge PR in the dock runs the task's merge.
    run.click(f'{prefix}-merge')

    def merge_message():
        return [m['text'] for m in run.messages(task) if 'toastty-task-merge' in m['text']]

    sent = wait_for('the task\'s agent to get the merge request', merge_message, timeout=60)
    record = run.get(task)
    run.check('Merge PR asks the task\'s agent to merge, as the Merge button does', len(sent) == 1, sent)
    run.check('the task records the merge request', record.get('mergeRequestedAt') is not None,
              {key: record.get(key) for key in ('mergeRequestedAt', 'merge', 'mergedAt')})
    wait_for('the card to show the merge under way', lambda: 'Merging PR #22' in run.texts(prefix), timeout=30)
    run.check('the merge under way offers no second Merge', not ui.exists(f'{prefix}-merge'), run.texts(prefix)[:600])
    run.capture('merging')
    run.step('Merge PR ran the task\'s merge', message=sent, card=run.texts(prefix)[:600])

    # 6. The pull request merges: the card closes to one line.
    run.update_pr(task, state='MERGED', mergedAt=skill.now_iso())
    wait_for('the closed card', lambda: ui.exists(f'{prefix}-closed'), timeout=90)
    closed = run.texts(f'{prefix}-closed') or run.texts(prefix)
    run.check('the closed card says the pull request merged', 'PR #22 merged' in closed, closed)
    run.check('the closed card has no buttons',
              not any(ui.exists(f'{prefix}-{part}') for part in ('merge', 'complete', 'reply')), run.texts(prefix))
    run.capture('closed')
    run.step('the merged pull request closed the card', closed=closed, stage=run.stage(task))

    # 7. A task with no pull request comes as a review card too, and its
    # Complete Task does what the top bar's Complete Task does.
    answer = run.create_task('Assess the export API options', status='working')
    skill.publish_report(run, answer, '', text=ASSESSMENT_REPORT)
    run.reply(answer, skill.ASSESSMENT + ' The assessment report is in the Scratchpad.')
    run.cli('task', 'ready-for-review', answer.id)
    run.status(answer, 'idle')
    run.wait_task(answer, 'ready for review', lambda t: t['stage'].get('attention') == 'readyForReview')
    turns = run.new_turns(wake=True)
    said = run.said(turns)
    theirs = [c for c in cards_in(said) if str(c.get('task', '')).upper() == answer.id.upper()]
    run.check('the coordinator brings a task with no pull request as a review card too', len(theirs) == 1, said)
    require(len(theirs) == 1, f'No review card for the task with no pull request: {said[-2000:]}')
    answer_prefix = f'toastty-card-{theirs[0].get("id", "")}'
    run.check('nothing is sent to the task with no pull request', run.messages(answer) == [], run.messages(answer))
    run.cli('coordinator', 'open')
    ui.activate()
    wait_for('the card\'s Complete Task', lambda: ui.exists(f'{answer_prefix}-complete'), timeout=60)
    run.check('the card says that the task has no pull request', ui.exists(f'{answer_prefix}-no-pull-request'),
              run.texts(answer_prefix)[:600])
    run.check('the card has Reply and no Merge', ui.exists(f'{answer_prefix}-reply') and not ui.exists(f'{answer_prefix}-merge'),
              run.texts(answer_prefix)[:600])
    run.capture('complete-task-card')
    run.step('the coordinator brought the task with no pull request as a card', card=theirs[0],
             shown=run.texts(answer_prefix)[:800])
    # The top bar's confirmation: a modal alert with Complete Task and
    # Cancel. The app's socket waits while it is open, so only the
    # Accessibility driver reads it.
    cancel_before = ui.has_label('Cancel')
    run.click(f'{answer_prefix}-complete')
    try:
        asked = wait_for('the Complete Task alert', lambda: ui.has_label('Cancel'), timeout=15)
    except AssertionError:
        asked = False
    run.check('Complete Task asks first, as the top bar\'s does', asked and not cancel_before,
              dict(cancelBefore=cancel_before), required=False)
    ui.ax('key', 'return')
    record = run.wait_task(answer, 'Done', lambda t: t.get('doneAt'), timeout=30)
    run.check('Complete Task marks the task Done, after the alert', bool(record), run.stage(answer))
    wait_for('the card to close', lambda: ui.exists(f'{answer_prefix}-closed'), timeout=60)
    done_line = run.texts(f'{answer_prefix}-closed') or run.texts(answer_prefix)
    run.check('the completed task\'s card closes to "Done"', 'Done' in done_line, done_line)
    run.check('the closed card has no buttons',
              not any(ui.exists(f'{answer_prefix}-{part}') for part in ('merge', 'complete', 'reply')),
              run.texts(answer_prefix))
    run.capture('completed')
    run.step('Complete Task completed the task and closed its card', closed=done_line, stage=run.stage(answer))

    # 8. A relaunch draws the same closed cards from the saved conversation.
    skill.coordinator_check.wait_for_layout(run.runtime_home, '"isCoordinator"')
    time.sleep(3)
    run.instance.kill()
    run.start_instance()
    wait_for('the coordinator after the relaunch', lambda: run.coordinator().get('sessionID'), timeout=120)
    run.cli('coordinator', 'open')
    run.ui.activate()
    run.ui.dismiss_notice()
    wait_for('the closed card after the relaunch', lambda: run.ui.exists(f'{prefix}-closed'), timeout=120)
    run.check('after a relaunch the chat draws the closed card again', 'PR #22 merged' in run.texts(f'{prefix}-closed'),
              run.texts(prefix))
    run.check('after a relaunch the completed task\'s card is closed too', run.ui.exists(f'{answer_prefix}-closed'),
              run.texts(answer_prefix))
    run.capture('relaunch')
    run.step('the relaunch drew the same closed card')


def run_status_check(run):
    """--scenario status: notes, stopped cards, a released card and the
    count, from the real coordinator's messages."""
    run.boot()
    run.project('app', release=True)
    hooked, network_up = run.failing_project('hooked')
    run.seed_policy()
    run.open_coordinator()
    direct = run.direct_session_started()
    run.check('the coordinator runs as a direct session' if run.options.direct_session
              else 'the coordinator runs in its terminal', direct == run.options.direct_session, direct)
    require(direct == run.options.direct_session, 'The coordinator does not run the way the check asked for')
    ui = run.ui
    _, trust = ui.ax('status')
    require('trusted=true' in trust and 'locked=false' in trust,
            f'BLOCKED: the cards need Accessibility and an unlocked screen: {trust}')

    # 1. An agent error: the coordinator sends one continue and says so in
    # a note.
    broken = run.create_task('Fix the export button', status='working')
    run.reply(broken, 'I am rewriting the export button handler.')
    run.status(broken, 'error')
    run.wait_task(broken, 'an agent error', lambda t: t['stage'].get('attention') == 'agentError')
    turns = run.new_turns(wake=True)
    said = run.said(turns)
    run.check('the coordinator sends the task one continue', len(run.messages(broken)) == 1, run.messages(broken))
    notes = [card for card in cards_in(said) if card.get('kind') == 'note']
    run.check('the coordinator writes what it did as a note card', notes, said)
    run.step('the coordinator answered the agent error', notes=notes, said=said[-1500:])
    run.cli('coordinator', 'open')
    ui.activate()
    ui.dismiss_notice()
    if notes:
        note_id = notes[0].get('id', '')
        wait_for('the note\'s row', lambda: ui.exists(f'toastty-card-{note_id}-line'), timeout=60)
        run.check('the chat draws the note as one row with its task\'s chip',
                  ui.exists(f'toastty-card-{note_id}-task') or ui.exists(f'toastty-card-{note_id}-unknown-task'),
                  run.texts(f'toastty-card-{note_id}'))
        chat = ui.chat()
        run.check('the chat shows the note, not the block\'s data', '"kind"' not in chat and '```toastty-cards' not in chat,
                  chat[-1500:])
        run.capture('note-row')
        run.click(f'toastty-card-{note_id}-toggle')
        wait_for('the note\'s whole text', lambda: ui.exists(f'toastty-card-{note_id}-text'), timeout=15)
        run.capture('note-open')
        run.click(f'toastty-card-{note_id}-toggle')

    # 2. The error comes back after the continue: a stopped card that offers
    # the task's terminal, and the count.
    run.status(broken, 'working')
    time.sleep(4)
    run.status(broken, 'error')
    stopped, turns = run.card_for(broken, 'stopped')
    run.check('after its continue, the coordinator brings the stopped task as a stopped card', stopped, run.said(turns))
    require(stopped, f'No stopped card for the agent error: {run.said(turns)[-2000:]}')
    prefix = f'toastty-card-{stopped.get("id", "")}'
    run.check('the stopped card is valid: an ID of one word, the task ID, its own text',
              CARD_ID.match(stopped.get('id', '')) and UUID_FORM.match(str(stopped.get('task', '')))
              and isinstance(stopped.get('text'), str) and stopped['text'].strip(), stopped)
    run.cli('coordinator', 'open')
    ui.activate()
    wait_for('the stopped card\'s Open Terminal', lambda: ui.exists(f'{prefix}-open-terminal'), timeout=60)
    run.check('the band says why the task stopped', 'agent error' in run.texts(f'{prefix}-stop'), run.texts(prefix)[:600])
    run.check('the stopped card has Reply', ui.exists(f'{prefix}-reply'), run.texts(prefix)[:600])
    run.check('the stopped card offers no Retry or Clean Up: the task offers neither',
              not ui.exists(f'{prefix}-retry') and not ui.exists(f'{prefix}-clean-up'), run.texts(prefix)[:600])
    wait_for('the count', lambda: ui.exists('toastty-waiting-cards'), timeout=30)
    run.check('the count says that one card waits', '1 card waits' in run.count_text(), run.count_text())
    run.capture('stopped-card-open-terminal-full-view')
    run.step('the full view draws the stopped card and the count', card=run.texts(prefix)[:800], count=run.count_text())

    # Open Terminal: the task's space, with the agent's terminal focused,
    # and the chat in the dock.
    run.click(f'{prefix}-open-terminal')
    wait_for('the task\'s space', lambda: run.selected_workspace() == broken.space, timeout=20)
    wait_for('the chat in the dock', lambda: ui.exists('coordinator.dock'), timeout=20)
    panel = run.get(broken)['agentState'].get('panelID')
    focused = run.instance.query('workspace.snapshot', workspaceID=broken.space).get('focusedPanelID')
    run.check('Open Terminal focuses the task\'s agent terminal', panel and focused == panel,
              dict(agentPanel=panel, focused=focused), required=False)
    wait_for('the card in the dock', lambda: ui.exists(f'{prefix}-open-terminal'), timeout=30)
    run.capture('stopped-card-dock')
    run.step('Open Terminal opened the task\'s space', panel=panel, focused=focused)

    # The agent works again: the card closes and the count goes away.
    run.status(broken, 'working')
    wait_for('the stopped card to close', lambda: ui.exists(f'{prefix}-closed'), timeout=60)
    closed = run.texts(f'{prefix}-closed') or run.texts(prefix)
    run.check('the card closes to "No longer stopped" when the task works again', 'No longer stopped' in closed, closed)
    wait_for('the count to go', lambda: not ui.exists('toastty-waiting-cards'), timeout=30)
    run.check('the count goes away when no card waits', not ui.exists('toastty-waiting-cards'), run.count_text())
    run.capture('stopped-card-closed')
    run.status(broken, 'idle')

    # 3. A release reports its tag: a released card.
    release = run.cli('task', 'release', '--workspace', run.get(broken)['workspaceID'])

    def release_started():
        record = run.cli('task', 'get', release['taskID'])
        return record if record['setup']['state'] == 'started' else None

    release_task = skill.Task(run, wait_for('the release task to start', release_started, timeout=90), 'app')
    run.tasks.append(release_task)
    wait_for('the release agent', lambda: run.agent_start(release_task.session), timeout=30)
    app = run.project('app')
    subprocess.run(['git', '-C', str(app), 'tag', 'v0.10.1'], check=True, capture_output=True)
    subprocess.run(['git', '-C', str(app), 'push', '-q', 'origin', 'v0.10.1'], check=True, capture_output=True)
    report = run.root / 'release-report.json'
    report.write_text(json.dumps(dict(tags=[dict(tag='v0.10.1', taskIDs=[])])))
    agent = run.get(release_task)['agentState']
    done = subprocess.run([str(run.cli_path), '--json', 'task', 'release-complete', '--text-file', str(report)],
                          env=dict(run.environment, TOASTTY_SESSION_ID=agent['sessionID'], TOASTTY_PANEL_ID=agent['panelID']),
                          capture_output=True, text=True, timeout=120)
    require(done.returncode == 0, f'release-complete failed: {done.stdout} {done.stderr}')
    run.status(release_task, 'idle')
    turns = run.tell_in_chat('The release finished. What did it ship?')
    released = [card for card in cards_in(run.said(turns))
                if str(card.get('task', '')).upper() == release_task.id.upper() and card.get('kind') == 'released']
    run.check('the coordinator brings the finished release as a released card', released, run.said(turns))
    if released:
        release_prefix = f'toastty-card-{released[-1].get("id", "")}'
        wait_for('the released card\'s tile', lambda: ui.exists(f'{release_prefix}-tag-v0.10.1'), timeout=60)
        run.check('the released card shows the reported tag and what it ships',
                  'ships no tracked task' in run.texts(release_prefix), run.texts(release_prefix)[:600])
        run.check('a release asks nothing: no count', not ui.exists('toastty-waiting-cards'), run.count_text())
        run.capture('released-card')
        run.step('the released card shows the release\'s tag', card=run.texts(release_prefix)[:800])

    # 4. A setup that fails twice: a stopped card with Retry Setup.
    created = run.cli('task', 'create', 'Composer blank line', '--root', str(hooked), '--start-work')
    failing = skill.Task(run, dict(taskID=created['taskID'], title='Composer blank line',
                                   setup=dict(taskSpaceWorkspaceID=None, sessionID=None)), 'hooked')
    run.wait_task(failing, 'a failed setup', lambda t: t['stage'].get('attention') == 'setupFailed', timeout=120)
    retry_card, turns = run.card_for(failing, 'stopped')
    run.check('the coordinator retries the setup once itself',
              any(re.search(r'task\s+retry\b', command) for turn in turns for command in turn['commands']),
              [command for turn in turns for command in turn['commands']][-20:], required=False)
    run.check('after its retry, the coordinator brings the failed setup as a stopped card', retry_card, run.said(turns))
    require(retry_card, f'No stopped card for the failed setup: {run.said(turns)[-2000:]}')
    retry_prefix = f'toastty-card-{retry_card.get("id", "")}'
    run.cli('coordinator', 'open')
    ui.activate()
    wait_for('the stopped card\'s Retry Setup', lambda: ui.exists(f'{retry_prefix}-retry'), timeout=60)
    run.check('the band says that the setup failed', 'setup failed' in run.texts(f'{retry_prefix}-stop'),
              run.texts(retry_prefix)[:600])
    run.check('the count says that one card waits', '1 card waits' in run.count_text(), run.count_text())
    run.capture('stopped-card-retry-setup')

    # 5. A relaunch draws the same rows, closed card, released card and count.
    skill.coordinator_check.wait_for_layout(run.runtime_home, '"isCoordinator"')
    time.sleep(3)
    run.instance.kill()
    run.start_instance()
    ui = run.ui
    wait_for('the coordinator after the relaunch', lambda: run.coordinator().get('sessionID'), timeout=120)
    run.cli('coordinator', 'open')
    ui.activate()
    ui.dismiss_notice()
    wait_for('the stopped card after the relaunch', lambda: ui.exists(f'{retry_prefix}-retry'), timeout=120)
    run.check('after a relaunch the closed card is closed again', 'No longer stopped' in run.texts(f'{prefix}-closed'),
              run.texts(prefix))
    run.check('after a relaunch the count is the same', '1 card waits' in run.count_text(), run.count_text())
    if notes:
        run.check('after a relaunch the note is a row again', ui.exists(f'toastty-card-{notes[0].get("id", "")}-line'))
    if released:
        run.check('after a relaunch the released card shows its tag', ui.exists(f'{release_prefix}-tag-v0.10.1'))
    run.capture('relaunch')
    run.step('the relaunch drew the same cards and count', count=run.count_text())

    # 6. Retry Setup runs the task's retry: the setup passes, the card
    # closes and the count goes away.
    network_up.write_text('up\n')
    run.click(f'{retry_prefix}-retry')
    record = run.wait_task(failing, 'a setup that passes', lambda t: t['setup']['state'] == 'started', timeout=120)
    run.check('Retry Setup on the card retries the task\'s setup, which passes', bool(record), run.stage(failing))
    wait_for('the card to close', lambda: ui.exists(f'{retry_prefix}-closed'), timeout=60)
    run.check('the card closes when the task no longer stops', 'No longer stopped' in run.texts(f'{retry_prefix}-closed'),
              run.texts(retry_prefix))
    wait_for('the count to go', lambda: not ui.exists('toastty-waiting-cards'), timeout=30)
    run.capture('retried')
    run.step('Retry Setup retried the setup and closed the card', stage=run.stage(failing))


def finish(run, failure):
    evidence = dict(status='failed', failure=failure, directSession=run.options.direct_session, steps=run.steps,
                    captures=run.captures, notes=run.notes)
    try:
        evidence['turns'] = run.turns()
        evidence['coordinator'] = run.coordinator()
    except Exception as error:  # noqa: BLE001 - keep what there is
        evidence['collectError'] = repr(error)
    evidence['checks'] = run.checks
    required = [c for c in run.checks if c['required']]
    passed = failure is None and bool(required) and all(c['passed'] for c in required)
    evidence['status'] = 'passed' if passed else 'failed'
    try:
        if run.instance:
            run.instance.kill()
    except Exception:  # noqa: BLE001
        pass
    for name in ('policy.md', 'ledger.md', 'AGENTS.md'):
        if (run.folder / name).is_file():
            shutil.copyfile(run.folder / name, run.artifacts / name)
    for source, name in ((run.bin / 'agent/events.jsonl', 'task-agent-events.jsonl'),
                         (run.runtime_home / 'logs/toastty.log', 'instance.log')):
        if source.is_file():
            shutil.copyfile(source, run.artifacts / name)
    project = steer.claude_project_directory(run.folder)
    if project.is_dir():
        for path in project.glob('*.jsonl'):
            shutil.copyfile(path, run.artifacts / f'coordinator-transcript-{path.name}')
        # Only the project for this run's unique temporary folder.
        shutil.rmtree(project, ignore_errors=True)
    (run.artifacts / 'result.json').write_text(json.dumps(evidence, indent=2, default=str))
    shutil.rmtree(run.root, ignore_errors=True)
    return passed


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--direct-session', action='store_true', help='run the coordinator as a direct session')
    parser.add_argument('--scenario', choices=('review', 'status'), default='review',
                        help='review: the review cards; status: notes, stopped and released cards, and the count')
    parser.add_argument('--model', default='claude-opus-5-5', help='the [coordinator] model; empty for the profile default')
    parser.add_argument('--effort', default='high', help='the [coordinator] effort; empty for the profile default')
    parser.add_argument('--permission-mode', dest='permission_mode', default='default',
                        help="the coordinator's Claude permission mode, as the skill check passes it")
    parser.add_argument('--gui-session', action='store_true',
                        help='rerun through Terminal in the GUI session, where the Claude login is readable')
    options = parser.parse_args()
    name = NAME + ('-status' if options.scenario == 'status' else '') + ('-direct' if options.direct_session else '')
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
        (run_status_check if options.scenario == 'status' else run_check)(run)
    except Exception as error:  # noqa: BLE001 - always keep the evidence
        failure = f'{error!r}\n{traceback.format_exc()[-3000:]}'
        say('STOPPED', failure)
        try:
            run.capture('failure')
            run.notes.append(dict(chatAtFailure=run.ui.chat()[-3000:] if run.ui else ''))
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
