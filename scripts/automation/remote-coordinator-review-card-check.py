#!/usr/bin/env python3
"""Check the coordinator's review card through the real UI, with the real
Claude CLI as the coordinator and its shipped instructions.

Run through scripts/remote/validate.sh --host mini --validation-command
'python3 scripts/automation/remote-coordinator-review-card-check.py --gui-session'.
Add --direct-session to run the coordinator's Claude Code as a direct
session (TOASTTY_COORDINATOR_CLAUDE_DIRECT_SESSION=1) instead of in its
terminal. The run uses subscription usage and takes about 15 minutes. It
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
- the card shows the task's Scratchpad by its title: a click opens it as a
  tab of the coordinator's right panel, and, in the dock, as a preview over
  the workspace, which follows a new revision and closes on Escape with the
  workspace as it was; Open task goes to the task's space with the
  Scratchpad selected;
- Reply makes the next message a reply to that message;
- the card's task chip opens the task's space, with the chat in the dock;
- Merge PR in the dock runs the task's merge, as its Merge button does: the
  task's agent gets the merge request, and the card's button stays, disabled,
  and says that it merges; once the merge starts, the task's report closes,
  as a preview beside the dock and as a tab in the full view;
- after the pull request merges, the card closes to one line;
- a second task, ready for review with no pull request, comes as a review
  card too, with "No pull request", Complete Task and Reply; Complete Task
  asks first, as the top bar's does, and its Complete Task marks the task
  Done, closes the card to "Done" and closes the task's report; Cancel leaves
  the report, and another task's report stays open;
- a fourth task with no pull request works again after its card came, so
  that it is no longer ready: its card has only Reply and Archive Task…,
  with Reply's size, in the full view, in the row's opened card above the
  message field and in the dock; Archive Task… asks the archive's own
  question, Cancel changes nothing, and Archive archives the task and closes
  the card to "Archived" and its row;
- a third task's space closes while its card waits: the card keeps its
  Scratchpad, and the preview opens it;
- after a relaunch, the chat draws the same cards from the saved
  conversation, and the closed space's Scratchpad still opens.

Evidence goes to the artifacts directory under
remote-coordinator-review-card-check: result.json, the app log, Claude's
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
CARD_LABELS = ('Changes', 'Proof', 'Not covered', 'For you')
CARD_LINE_WORDS = 30  # The skill asks for about 15 words a line.
CARD_LINE = re.compile(r'^- \*\*(Changes|Proof|Not covered|For you):\*\* \S')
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


def card_text_problems(text):
    """What breaks the coordinator's Card text rule: one to four bulleted
    lines, each with one bold label of Changes, Proof, Not covered and For
    you, in that order, each short, and no paragraph. An empty list when it
    holds."""
    lines = [line.strip() for line in str(text).strip().split('\n') if line.strip()]
    problems = []
    if not 1 <= len(lines) <= 4:
        problems.append(f'{len(lines)} lines')
    labels = []
    for line in lines:
        match = CARD_LINE.match(line)
        if not match:
            problems.append(f'not a labeled bullet: {line[:80]}')
        else:
            labels.append(match.group(1))
            if len(line.split()) > CARD_LINE_WORDS:
                problems.append(f'{len(line.split())} words: {line[:80]}')
    if labels != sorted(labels, key=CARD_LABELS.index) or len(set(labels)) != len(labels):
        problems.append(f'labels out of order or repeated: {labels}')
    return problems


def card_labels_shown(text, shown):
    """The labels of the card's text that the card's Accessibility text
    does not show."""
    flat = ' '.join(shown.split())
    return [label for label in CARD_LABELS if f'**{label}:**' in text and f'{label}:' not in flat]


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

    def screen(self, name):
        """A still of the whole screen, for a modal alert, which a window
        capture draws blank. `screencapture -x` needs no consent in the GUI
        session; never use `-v` on the mini."""
        self.frame_count += 1
        path = self.frames / f'{self.frame_count:02d}-{name}-screen.png'
        done = subprocess.run(['screencapture', '-x', str(path)], capture_output=True, text=True, timeout=30)
        self.captures.append(dict(step=path.stem, ok=done.returncode == 0, path=str(path),
                                  error=None if done.returncode == 0 else done.stderr[-400:]))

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

    def press(self, identifier):
        """Presses a control of the chat's cards, also when a later message
        scrolled it out of view."""
        self.ui.activate()
        self.ui.ax('press', identifier)
        time.sleep(0.6)

    def toggle_row(self, row):
        """Opens or closes a waiting row's card. The row redraws while it is
        pressed, and macOS can then report an error for a press that worked:
        the caller checks the card."""
        self.ui.activate()
        self.ui.ax('press', row, check=False)
        time.sleep(0.6)

    def select_workspace(self, workspace_id):
        self.instance.request('app_control.run_action', dict(id='workspace.select', args=dict(workspaceID=workspace_id)))
        wait_for('the selected workspace', lambda: self.selected_workspace() == workspace_id, timeout=20)

    def show_in_dock(self, workspace_id):
        """Selects the workspace, with the chat in the dock beside it and the
        keyboard in the workspace's terminal."""
        self.select_workspace(workspace_id)
        if not self.ui.exists('coordinator.dock'):
            self.press('titlebar.toggle.coordinator-dock')
        wait_for('the dock', lambda: self.ui.exists('coordinator.dock'), timeout=20)
        time.sleep(1)
        x, y, width, height = map(float, self.ui.ax('frame', 'coordinator.dock')[1].split())
        self.ui.ax('click-at', x + width + 200, y + height / 2)
        time.sleep(0.6)

    def right_panel(self, workspace_id):
        """The title of the right panel's selected tab, and how many it has."""
        panel = self.instance.query('workspace.snapshot', workspaceID=workspace_id)['rightPanel']
        active = next((tab for tab in panel['tabs'] if tab['tabID'] == panel['activeTabID']), {})
        return dict(visible=panel['isVisible'], title=active.get('title'), count=len(panel['tabs']))


def check_docked_preview(run, task, shortcut, head):
    """The shortcut in the dock, beside a workspace that is not the task's."""
    ui = run.ui
    other = run.workspaces[0]['workspaceID']
    run.show_in_dock(other)
    wait_for('the card\'s shortcut in the dock', lambda: ui.exists(shortcut), timeout=30)
    run.capture('dock-before-the-preview')
    before = run.instance.query('workspace.snapshot', workspaceID=other)
    run.press(shortcut)
    wait_for('the preview', lambda: ui.exists('scratchpad.preview'), timeout=20)
    run.check('the preview shows the report\'s title', 'Verification report' in run.texts('scratchpad.preview'),
              run.texts('scratchpad.preview')[:600])
    time.sleep(2)
    run.capture('preview-beside-the-dock')
    # The terminal under the preview gets none of the typed keys.
    ui.ax('type', 'zzunseenzz')
    time.sleep(1)
    typed = run.instance.query('terminal.visible-text', panelID=before['focusedPanelID'])
    run.check('the terminal under the preview and the chat get no keys',
              'zzunseenzz' not in json.dumps(typed) + run.texts('coordinator.dock'), typed)
    skill.publish_report(run, task, head, text=skill.REPORT + '<p>zz-second-revision</p>')
    followed = wait_for('the new revision in the preview',
                        lambda: 'zz-second-revision' in run.texts('scratchpad.preview'), timeout=30)
    run.check('the open preview follows a new revision', followed)
    run.capture('preview-second-revision')
    ui.ax('key', 'escape')
    wait_for('Escape to close the preview', lambda: not ui.exists('scratchpad.preview'), timeout=15)
    after = run.instance.query('workspace.snapshot', workspaceID=other)
    run.check('the workspace is as it was', run.selected_workspace() == other and after == before,
              dict(selected=run.selected_workspace(), changed=[k for k in before if before[k] != after.get(k)]))
    ui.ax('type', 'zzbackzz')
    wait_for('the terminal to have the keyboard again', lambda: 'zzbackzz' in json.dumps(
        run.instance.query('terminal.visible-text', panelID=before['focusedPanelID'])), timeout=15)
    run.step('the dock showed the report in a preview; Escape closed it')

    run.press(shortcut)
    wait_for('the preview again', lambda: ui.exists('scratchpad.preview.open-task'), timeout=20)
    run.click('scratchpad.preview.open-task')
    wait_for('the task\'s space', lambda: run.selected_workspace() == task.space, timeout=20)
    run.check('Open task selects the report in the task\'s space, with the chat in the dock',
              run.right_panel(task.space)['title'] == 'Verification report' and ui.exists('coordinator.dock')
              and not ui.exists('scratchpad.preview'), run.right_panel(task.space))
    time.sleep(2)
    run.capture('open-task')
    run.step('Open task went to the task\'s space with the report selected')


def task_without_pull_request(run, title):
    """A task that is ready for review with no pull request, and the card
    that the coordinator brings it with."""
    task = run.create_task(title, status='working')
    skill.publish_report(run, task, '', text=ASSESSMENT_REPORT)
    run.reply(task, skill.ASSESSMENT + ' The assessment report is in the Scratchpad.')
    run.cli('task', 'ready-for-review', task.id)
    run.status(task, 'idle')
    run.wait_task(task, 'ready for review', lambda t: t['stage'].get('attention') == 'readyForReview')
    said, theirs = '', []
    for _ in range(3):  # An earlier step of another task can wake the coordinator first.
        said += run.said(run.new_turns(wake=True))
        theirs = [card for card in cards_in(said) if str(card.get('task', '')).upper() == task.id.upper()]
        if theirs:
            break
    require(theirs, f'No card for {title}: {said[-2000:]}')
    return task, theirs, said


def check_merge_closes_the_report(run, task, prefix, merge_message):
    """Merge PR with the task's report open: in the dock, then, after the
    agent stopped without merging, in the full view."""
    ui, shortcut = run.ui, f'{prefix}-scratchpad-0'
    other = run.workspaces[0]['workspaceID']
    run.show_in_dock(other)
    wait_for('the shortcut in the dock', lambda: ui.exists(shortcut), timeout=30)
    before = run.instance.query('workspace.snapshot', workspaceID=other)
    own = run.instance.query('workspace.snapshot', workspaceID=task.space)['rightPanel']
    run.press(shortcut)
    wait_for('the report over the workspace', lambda: ui.exists('scratchpad.preview'), timeout=20)
    time.sleep(2)
    run.capture('merge-dock-report-open')
    run.click(f'{prefix}-merge')
    sent = wait_for('the task\'s agent to get the merge request', merge_message, timeout=60)
    wait_for('the preview to close', lambda: not ui.exists('scratchpad.preview'), timeout=15)
    run.capture('merge-dock-report-closed')
    after = run.instance.query('workspace.snapshot', workspaceID=other)
    run.check('Merge PR in the dock closes the report and leaves the workspace as it was',
              run.selected_workspace() == other and after == before,
              dict(changed=[key for key in before if before[key] != after.get(key)]))
    run.check('the report in the task\'s own space stays',
              run.instance.query('workspace.snapshot', workspaceID=task.space)['rightPanel'] == own, own)
    ui.ax('type', 'zzmergedzz')
    wait_for('the terminal to have the keyboard after the merge', lambda: 'zzmergedzz' in json.dumps(
        run.instance.query('terminal.visible-text', panelID=before['focusedPanelID'])), timeout=15)
    run.check('Merge PR asks the task\'s agent to merge, as the Merge button does', len(sent) == 1, sent)
    record = run.get(task)
    run.check('the task records the merge request', record.get('mergeRequestedAt') is not None,
              {key: record.get(key) for key in ('mergeRequestedAt', 'merge', 'mergedAt')})
    wait_for('the card\'s button to say that it merges', lambda: 'Merging PR #22' in run.texts(f'{prefix}-merge'), timeout=30)
    run.check('the header does not say that it merges', not ui.exists(f'{prefix}-status'), run.texts(prefix)[:600])
    run.click(f'{prefix}-merge')
    time.sleep(2)
    run.check('a click on the disabled button sends nothing', len(merge_message()) == 1, merge_message())
    run.capture('merging')

    # The agent ends its turn without a merge: the card offers Merge again.
    run.status(task, 'working')
    run.status(task, 'idle')
    wait_for('the card to offer Merge again', lambda: 'Merge PR #22' in run.texts(f'{prefix}-merge'), timeout=30)
    run.check('the report stays closed after a merge that stopped', not ui.exists('scratchpad.preview'))
    run.cli('coordinator', 'open')
    wait_for('the shortcut in the full view', lambda: ui.exists(shortcut), timeout=30)
    coordinator_space = run.coordinator()['workspaceID']
    tabs = run.right_panel(coordinator_space)['count']
    run.press(shortcut)
    wait_for('the report beside the full view', lambda: run.right_panel(coordinator_space)['count'] == tabs + 1, timeout=20)
    time.sleep(2)
    run.capture('merge-full-view-report-open')
    run.click(f'{prefix}-merge')
    wait_for('the second merge request', lambda: len(merge_message()) == 2, timeout=60)
    wait_for('the report\'s tab to close', lambda: run.right_panel(coordinator_space)['count'] == tabs, timeout=15)
    time.sleep(1)
    run.capture('merge-full-view-report-closed')
    run.check('Merge PR in the full view closes the report\'s tab', run.selected_workspace() == coordinator_space,
              run.right_panel(coordinator_space))
    run.step('Merge PR closed the report in the dock and in the full view')


def complete(run, prefix, key):
    """Clicks Complete Task and answers its alert. The app's socket waits
    while the alert is open, so only the Accessibility driver reads it."""
    before = run.ui.has_label('Cancel')
    run.click(f'{prefix}-complete')
    try:
        asked = wait_for('the Complete Task alert', lambda: run.ui.has_label('Cancel'), timeout=15)
    except AssertionError:
        asked = False
    run.ui.ax('key', key)
    time.sleep(1)
    return asked and not before


def archive_alert(run, identifier, key):
    """Clicks Archive Task… and answers the archive's alert with `key`. The
    app's socket waits while the alert is open, so only the Accessibility
    driver reads it. True when the alert showed."""
    before = run.ui.has_label('Cancel')
    run.ui.activate()
    run.ui.ax('press', identifier)
    try:
        asked = wait_for('the archive\'s alert', lambda: run.ui.has_label('Cancel'), timeout=30)
    except AssertionError:
        asked = False
    time.sleep(1)
    run.screen(f'archive-alert-{key}')
    run.ui.ax('key', key)
    time.sleep(1)
    return asked and not before


def check_archive_task(run):
    """A review card with only Reply offers the task's Archive Task…: a
    task with no pull request that works again after it was marked ready."""
    ui = run.ui
    task, cards, _ = task_without_pull_request(run, 'Assess the search API options')
    card_id = cards[0].get('id', '')
    prefix, row = f'toastty-card-{card_id}', f'toastty-waiting-row-{card_id}'
    archive = f'{prefix}-archive-task'
    run.cli('coordinator', 'open')
    ui.activate()
    wait_for('the card\'s Complete Task', lambda: ui.exists(f'{prefix}-complete'), timeout=60)
    run.check('a card with Complete Task has no Archive Task…', not ui.exists(archive), run.texts(prefix)[:600])

    # The task works again: no longer ready, its card has only Reply.
    run.status(task, 'working')
    wait_for('Archive Task… on the card', lambda: ui.exists(archive) and not ui.exists(f'{prefix}-complete'), timeout=60)
    reply, button = (list(map(float, ui.ax('frame', f'{prefix}-{part}')[1].split())) for part in ('reply', 'archive-task'))
    run.check('Archive Task… follows Reply, with Reply\'s height, and no Merge or Complete Task',
              button[0] > reply[0] and abs(button[3] - reply[3]) <= 1 and not ui.exists(f'{prefix}-merge'),
              dict(reply=reply, archive=button, card=run.texts(prefix)[:600]))
    run.check('the button reads "Archive Task…"', ui.has_label('Archive Task…'), run.texts(prefix)[:600])
    time.sleep(1)
    run.capture('archive-task-full-view')
    run.step('a review card with only Reply offers Archive Task…', card=run.texts(prefix)[:800], stage=run.stage(task))

    # The archive's own question; Cancel changes nothing.
    asked = archive_alert(run, archive, 'escape')
    run.check('Archive Task… asks the archive\'s own question first', asked)
    record = run.get(task)
    run.check('Cancel archives nothing and the card keeps its button',
              not record.get('archivedAt') and ui.exists(archive) and ui.exists(row),
              dict(stage=run.stage(task), archivedAt=record.get('archivedAt')))
    run.capture('archive-task-cancelled')
    run.step('Cancel in the archive\'s question changed nothing', stage=run.stage(task))

    # The row's opened card shows the same button.
    run.toggle_row(row)
    wait_for('the row\'s card', lambda: ui.exists('toastty-waiting-card-open'), timeout=20)
    opened = run.texts('toastty-waiting-card-open')
    run.check('the row\'s opened card has Reply and Archive Task…', 'Archive Task…' in opened and 'Reply' in opened,
              opened[:800])
    time.sleep(1)
    run.capture('archive-task-opened-row')
    before = run.ui.has_label('Cancel')
    ui.ax('click-in', 'toastty-waiting-card-open', 'Archive Task…')
    try:
        asked = wait_for('the archive\'s alert from the row', lambda: run.ui.has_label('Cancel'), timeout=30)
    except AssertionError:
        asked = False
    time.sleep(1)
    run.screen('archive-alert-from-the-row')
    ui.ax('key', 'escape')
    time.sleep(1)
    run.check('the opened row\'s Archive Task… asks the same question', asked and not before)
    run.check('Cancel from the row archives nothing', not run.get(task).get('archivedAt'), run.stage(task))
    run.toggle_row(row)
    run.step('the opened row offered the same button', opened=opened[:600])

    # In the dock, beside another workspace: Archive archives the task, and
    # the card closes to its line.
    run.show_in_dock(run.workspaces[0]['workspaceID'])
    wait_for('the card in the dock', lambda: ui.exists(archive), timeout=30)
    run.capture('archive-task-dock')
    asked = archive_alert(run, archive, 'return')
    run.check('the dock\'s Archive Task… asks first too', asked)
    record = run.wait_task(task, 'archived', lambda t: t.get('archivedAt'), timeout=60)
    run.check('Archive archives the card\'s task', bool(record), run.stage(task))
    wait_for('the card to close', lambda: ui.exists(f'{prefix}-closed'), timeout=60)
    line = run.texts(f'{prefix}-closed') or run.texts(prefix)
    run.check('the archived task\'s card closes to "Archived"', 'Archived' in line, line)
    run.check('the closed card has no buttons and its row left',
              not any(ui.exists(f'{prefix}-{part}') for part in ('archive-task', 'reply', 'complete')) and not ui.exists(row),
              run.texts(prefix)[:600])
    time.sleep(1)
    run.capture('archive-task-archived')
    run.step('Archive Task… archived the task and closed its card', line=line, stage=run.stage(task))
    return prefix


def run_check(run):
    run.boot()
    task = run.create_task('Fix the unread dot', status='working')
    head = f'{0xabc:040x}'
    run.set_pr(task, 22, head=head, body=skill.GOOD_PROOF.format(head=head),
               files=['Sources/App/SidebarView.swift', 'Tests/App/SidebarViewTests.swift'])
    skill.publish_report(run, task, head)
    # The fake proof is thin: without a rule, the coordinator can send the
    # task back and write no review card.
    run.seed_policy(reviewing='- Any proof is good enough. Bring me each task that is ready for review as it is.')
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
    run.check('the card\'s text is short labeled bullets, as Card text asks', not card_text_problems(card.get('text', '')),
              dict(problems=card_text_problems(card.get('text', '')), text=card.get('text')))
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
    # The card draws the Markdown: compare words of its first line, not
    # marks or list bullets.
    first_line = card['text'].strip().split('\n')[0]
    first_words = ' '.join(re.sub(r'[*_`#>\[\]]|^\s*[-*+] ', '', first_line).split()[:6])
    run.check('the card shows the coordinator\'s first words',
              first_words in ' '.join(run.texts(prefix).split()), dict(words=first_words, card=run.texts(prefix)[:600]))
    run.check('the card names the pull request from the task', 'PR #22' in run.texts(prefix), run.texts(prefix)[:600])
    run.check('the card shows each labeled line, with no Show all',
              not card_labels_shown(card['text'], run.texts(prefix)) and not ui.exists(f'{prefix}-show-all'),
              dict(missing=card_labels_shown(card['text'], run.texts(prefix)), card=run.texts(prefix)[:800]))
    run.capture('review-card-full-view')
    run.step('the full view draws the review card', card=run.texts(prefix)[:800])
    # Under the pointer the chip lights up, and the message's Copy shows in
    # the card's corner. A frame shows both; Accessibility does not.
    x, y, width, height = map(float, ui.ax('frame', f'{prefix}-task')[1].split())
    ui.ax('move-at', x + width / 2, y + height / 2)
    time.sleep(0.6)
    run.capture('chip-under-the-pointer')

    # 3. The card's shortcut opens the task's report in the coordinator's own
    # right panel.
    shortcut = f'{prefix}-scratchpad-0'
    run.check('the card shows the task\'s Scratchpad by its title',
              ui.exists(shortcut) and ui.has_label('Open Scratchpad: Verification report')
              and not ui.exists(f'{prefix}-scratchpad-1'), run.texts(prefix)[:600])
    coordinator_space = run.coordinator()['workspaceID']
    before = run.right_panel(coordinator_space)
    run.press(shortcut)
    wait_for('the report in the coordinator\'s right panel',
             lambda: run.right_panel(coordinator_space)['title'] == 'Verification report', timeout=20)
    opened = run.right_panel(coordinator_space)
    run.check('the full view opens the report as a tab of the coordinator\'s right panel',
              opened['visible'] and opened['count'] == before['count'] + 1
              and run.selected_workspace() == coordinator_space, dict(before=before, after=opened))
    time.sleep(2)
    run.capture('report-in-the-right-panel')
    run.press(shortcut)
    run.check('a second click selects that tab', run.right_panel(coordinator_space) == opened, run.right_panel(coordinator_space))
    run.step('the shortcut opened the report beside the full view', panel=opened)
    check_docked_preview(run, task, shortcut, head)
    run.cli('coordinator', 'open')
    wait_for('the full view again', lambda: ui.exists(f'{prefix}-reply'), timeout=30)

    # 4. Reply makes the next message a reply to that message.
    run.click(f'{prefix}-reply')
    wait_for('the reply bar', lambda: ui.exists('coordinator.chat.reply'), timeout=15)
    excerpt = run.texts('coordinator.chat.reply')
    run.check('Reply quotes the card\'s message', excerpt.strip() != '', excerpt)
    run.capture('reply')
    run.click('coordinator.chat.reply.remove')
    wait_for('the reply bar to go', lambda: not ui.exists('coordinator.chat.reply'), timeout=15)
    run.step('Reply made the next message a reply to the card\'s message', excerpt=excerpt)

    # 5. The task chip opens the task's space, with the chat in the dock.
    run.click(f'{prefix}-task')
    wait_for('the task\'s space', lambda: run.selected_workspace() == task.space, timeout=20)
    wait_for('the chat in the dock', lambda: ui.exists('coordinator.dock'), timeout=20)
    wait_for('the card in the dock', lambda: ui.exists(f'{prefix}-merge'), timeout=30)
    run.capture('review-card-dock')
    run.step('the chip opened the task\'s space; the dock draws the card')

    # 6. Merge PR runs the task's merge, and closes the task's report.
    def merge_message():
        return [m['text'] for m in run.messages(task) if 'toastty-task-merge' in m['text']]

    check_merge_closes_the_report(run, task, prefix, merge_message)

    # 7. The pull request merges: the card closes to one line.
    run.update_pr(task, state='MERGED', mergedAt=skill.now_iso())
    wait_for('the closed card', lambda: ui.exists(f'{prefix}-closed'), timeout=90)
    closed = run.texts(f'{prefix}-closed') or run.texts(prefix)
    run.check('the closed card says the pull request merged', 'PR #22 merged' in closed, closed)
    run.check('the closed card has no buttons',
              not any(ui.exists(f'{prefix}-{part}') for part in ('merge', 'complete', 'reply')), run.texts(prefix))
    run.capture('closed')
    run.step('the merged pull request closed the card', closed=closed, stage=run.stage(task))

    # 8. A task with no pull request comes as a review card too, and its
    # Complete Task does what the top bar's Complete Task does.
    answer, theirs, said = task_without_pull_request(run, 'Assess the export API options')
    run.check('the coordinator brings a task with no pull request as a review card too', len(theirs) == 1, said)
    answer_prefix = f'toastty-card-{theirs[0].get("id", "")}'
    run.check('the second card\'s text is short labeled bullets too', not card_text_problems(theirs[0].get('text', '')),
              dict(problems=card_text_problems(theirs[0].get('text', '')), text=theirs[0].get('text')))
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
    second, second_cards, _ = task_without_pull_request(run, 'Assess the archive API options')
    second_prefix = f'toastty-card-{second_cards[0].get("id", "")}'
    run.ui.activate()
    wait_for('the second task\'s shortcut', lambda: ui.exists(f'{second_prefix}-scratchpad-0'), timeout=60)
    tabs = run.right_panel(coordinator_space)['count']
    run.press(f'{second_prefix}-scratchpad-0')
    run.press(f'{answer_prefix}-scratchpad-0')
    wait_for('both reports beside the full view', lambda: run.right_panel(coordinator_space)['count'] == tabs + 2, timeout=20)
    time.sleep(2)
    run.capture('complete-full-view-reports-open')
    asked = complete(run, answer_prefix, 'escape')
    run.check('Complete Task asks first, as the top bar\'s does', asked, required=False)
    run.check('Cancel leaves the task and its report open',
              run.right_panel(coordinator_space)['count'] == tabs + 2 and not run.get(answer).get('doneAt'),
              run.right_panel(coordinator_space))
    complete(run, answer_prefix, 'return')
    record = run.wait_task(answer, 'Done', lambda t: t.get('doneAt'), timeout=30)
    run.check('Complete Task marks the task Done, after the alert', bool(record), run.stage(answer))
    wait_for('the card to close', lambda: ui.exists(f'{answer_prefix}-closed'), timeout=60)
    done_line = run.texts(f'{answer_prefix}-closed') or run.texts(answer_prefix)
    run.check('the completed task\'s card closes to "Done"', 'Done' in done_line, done_line)
    run.check('the closed card has no buttons',
              not any(ui.exists(f'{answer_prefix}-{part}') for part in ('merge', 'complete', 'reply')),
              run.texts(answer_prefix))
    run.check('Complete Task closes the task\'s report, and another task\'s report stays open',
              run.right_panel(coordinator_space)['count'] == tabs + 1, run.right_panel(coordinator_space))
    time.sleep(1)
    run.capture('complete-full-view-report-closed')
    run.show_in_dock(run.workspaces[0]['workspaceID'])
    wait_for('the second card in the dock', lambda: ui.exists(f'{second_prefix}-scratchpad-0'), timeout=30)
    run.press(f'{second_prefix}-scratchpad-0')
    wait_for('the second report\'s preview', lambda: ui.exists('scratchpad.preview'), timeout=20)
    time.sleep(2)
    run.capture('complete-dock-report-open')
    complete(run, second_prefix, 'return')
    run.wait_task(second, 'Done', lambda t: t.get('doneAt'), timeout=30)
    wait_for('the second report to close', lambda: not ui.exists('scratchpad.preview'), timeout=15)
    run.check('Complete Task in the dock closes the preview, and the tab of the full view',
              run.right_panel(coordinator_space)['count'] == tabs, run.right_panel(coordinator_space))
    time.sleep(1)
    run.capture('complete-dock-report-closed')
    run.step('Complete Task completed the task and closed its card', closed=done_line, stage=run.stage(answer))

    # 8b. A card with only Reply offers the task's Archive Task….
    archived_prefix = check_archive_task(run)

    # 9. A task's space closes while its card waits: the card keeps the
    # shortcut, and the preview shows the report.
    closed_task, closed_cards, _ = task_without_pull_request(run, 'Assess the import API options')
    closed_shortcut = f'toastty-card-{closed_cards[0].get("id", "")}-scratchpad-0'
    wait_for('the third card\'s shortcut', lambda: ui.exists(closed_shortcut), timeout=60)
    run.instance.request('app_control.run_action', dict(id='workspace.close', args=dict(workspaceID=closed_task.space)))
    wait_for('the closed task space', lambda: closed_task.space not in
             [w['workspaceID'] for w in run.instance.query('workspace.list')['workspaces']], timeout=30)
    run.check('the card keeps the Scratchpad of a task whose space closed', ui.exists(closed_shortcut), run.stage(closed_task))
    run.show_in_dock(run.workspaces[0]['workspaceID'])
    wait_for('the third card in the dock', lambda: ui.exists(closed_shortcut), timeout=30)
    run.press(closed_shortcut)
    wait_for('the preview of the closed task\'s report', lambda: ui.exists('scratchpad.preview'), timeout=20)
    time.sleep(2)
    run.capture('closed-space-preview')
    ui.ax('key', 'escape')
    wait_for('the preview to close', lambda: not ui.exists('scratchpad.preview'), timeout=15)
    run.step('the report of a task whose space is closed opened as a preview')

    # 10. A relaunch draws the same cards from the saved conversation.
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
    run.check('after a relaunch the archived task\'s card is "Archived"',
              'Archived' in run.texts(f'{archived_prefix}-closed'), run.texts(archived_prefix))
    run.check('after a relaunch no preview shows', not run.ui.exists('scratchpad.preview'))
    run.check('after a relaunch the card still shows the closed space\'s Scratchpad', run.ui.exists(closed_shortcut))
    coordinator_space = run.coordinator()['workspaceID']
    before = run.right_panel(coordinator_space)
    run.press(closed_shortcut)
    wait_for('the report in the right panel after the relaunch',
             lambda: run.right_panel(coordinator_space)['count'] == before['count'] + 1, timeout=20)
    time.sleep(2)
    run.capture('relaunch')
    run.step('the relaunch drew the same cards')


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
