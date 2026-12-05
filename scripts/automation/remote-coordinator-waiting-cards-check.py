#!/usr/bin/env python3
"""Check the rows of cards that wait for the user, above the coordinator
chat's message field, through the real UI, with the real Claude CLI as the
coordinator and its shipped instructions.

Run through scripts/remote/validate.sh --host mini --validation-command
'python3 scripts/automation/remote-coordinator-waiting-cards-check.py --gui-session'.
Add --direct-session to run the coordinator's Claude Code as a direct
session (TOASTTY_COORDINATOR_CLAUDE_DIRECT_SESSION=1) instead of in its
terminal. The run uses subscription usage and takes about 25 minutes. It
needs the remote Mac's screen unlocked.

The check reuses the setup of remote-coordinator-stopped-card-check.py: its
own instance of the wrapper's build, with a throwaway runtime home and user
home; the coordinator is the real, authenticated Claude CLI; the tasks'
agents are fakes that record what they read; GitHub is a fake `gh`. It does
not touch the installed app.

The check proves from the chat's own Accessibility tree, with real clicks:
- with no card that waits there are no rows; a review, a question and a
  stopped card each get one;
- the arrow at the end of a row opens its card above the row, and a second
  click at the same point closes it; the message field keeps the keyboard
  and its text, and nothing is merged, answered or sent;
- a card that arrives while one is open joins at the top, and the open
  card's row stays where it is;
- a task's permission request is a row directly above the task's review; its
  card opens from the row, and Approve there goes to the task's agent;
- an answered card keeps its place, also when its task merges, until the
  pointer leaves the rows;
- a choice that the user makes on a question's card in the full view is the
  one that the row's card sends in the dock;
- eight cards wait in the full view and in the dock; the divider makes the
  rows lower and higher;
- after a relaunch, the rows list three cards, of which two are in messages
  before the newest 200 events, and the dragged heights are as they were;
- Show in chat scrolls the chat to such an old card;
- a row leaves after any action on its card: Merge, while the merge runs;
  a Reply on one of two review cards of one message, once it is sent, and
  only that card's row; a Reply on a task's permission request; the reply
  quotes its card, and a click on the quote shows the card's message; after
  a relaunch the rows stay away;
- Archive Task… on a card with only Reply, from the row's card, asks the
  archive's own question; Archive archives the task and ends the row with
  "Archived", and the row stays away after a relaunch.

Add --phone to pair an iPhone simulator with the check's Mac
(live_phone.py): after the Mac's reply, the phone's rows lack the card that
got the reply, and the Mac's list of cards names it.

Evidence goes to the artifacts directory under
remote-coordinator-waiting-cards-check: result.json, the app log, Claude's
transcripts, the task agents' events and, when the build can capture its
windows, PNG frames under frames/.
"""

import argparse
import importlib.util
import json
from pathlib import Path
import shutil
import subprocess
import time

HERE = Path(__file__).resolve().parent
NAME = 'remote-coordinator-waiting-cards-check'
AREA = 'toastty-waiting-cards'
OPEN = 'toastty-waiting-card-open'
DIVIDER = 'toastty-waiting-cards-divider'
COMPOSER = 'coordinator.chat.composer'
ARROW_INSET = 19
PAGE = 200


def load(name, file):
    spec = importlib.util.spec_from_file_location(name, HERE / file)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


stopped = load('stopped_card_check', 'remote-coordinator-stopped-card-check.py')
question = load('question_card_check', 'remote-coordinator-question-card-check.py')
live_phone = load('live_phone', 'live_phone.py')
review, quick, skill = stopped.review, stopped.quick, stopped.skill
require, wait_for = skill.require, skill.wait_for
cards_in, card_for = review.cards_in, stopped.card_for


class Run(stopped.Run):
    def __init__(self, options, artifacts, bundle, claude):
        super().__init__(options, artifacts, bundle, claude)
        self.name = 'waiting-cards'
        self.phone = None
        if options.phone:
            self.gateway_port, proxy_port = skill.steer.free_port(), skill.steer.free_port()
            device = live_phone.Device(skill.steer.IDENTITY)
            live_phone.save_devices(self.runtime_home, [device])
            self.phone = live_phone.Phone(self.root, artifacts, device, self.gateway_port, proxy_port)

    def start_instance(self):
        if self.phone is None:
            return super().start_instance()
        # As the cards check: Remote Access on a loopback port, for the phone.
        self.environment['TOASTTY_EVIDENCE_DIR'] = str(self.frames)
        self.environment.pop(review.DIRECT_SESSION, None)
        if self.options.direct_session:
            self.environment[review.DIRECT_SESSION] = '1'
        arguments = (*skill.base.START_OFFER_ANSWERED, '-toastty.claudeSkillsProvisionedNoticeDidShow', 'YES',
                     '-toastty.remoteAccess.enabled', 'YES', '-toastty.remoteAccess.port', str(self.gateway_port),
                     '-toastty.remoteAccess.tailnetOrigin', self.phone.origin)
        self.instance = skill.Instance(self.binary, self.environment, self.environment['TOASTTY_SOCKET_PATH'],
                                       self.runtime_home, self.artifacts / 'app.log', arguments=arguments)
        self.workspaces = self.instance.wait_until_ready()
        self.pid = self.instance.process.pid
        self.ui = quick.UI(self.artifacts, self.pid)

    def capture(self, name):
        """A frame of the app's windows, or, when this build captures none, a
        still of the chat's part of the screen. Never a recording: one from
        Terminal makes macOS ask for consent on the shared Mac's screen."""
        super().capture(name)
        frame = self.captures[-1]
        if frame.get('ok'):
            return
        rect = self.frame('coordinator.chat')
        path = self.frames / f'{frame["step"]}.png'
        region = ['-R', ','.join(str(int(value)) for value in rect)] if rect else []
        done = subprocess.run(['screencapture', '-x', *region, str(path)], capture_output=True, text=True, timeout=30)
        frame.update(ok=done.returncode == 0 and path.is_file(), path=str(path), still=True,
                     error=(done.stdout + done.stderr).strip() or None)

    def still(self, name):
        """A still of the whole screen, for a modal alert, which a window
        capture draws blank."""
        self.frame_count += 1
        path = self.frames / f'{self.frame_count:02d}-{name}-screen.png'
        done = subprocess.run(['screencapture', '-x', str(path)], capture_output=True, text=True, timeout=30)
        self.captures.append(dict(step=path.stem, ok=done.returncode == 0, path=str(path), still=True,
                                  error=None if done.returncode == 0 else done.stderr[-400:]))

    def ready(self, title, number=None):
        """A task that is ready for review, with a pull request when it has
        a number."""
        task = self.create_task(title, status='working')
        if number is None:
            self.reply(task, 'The answer is in this message: the cache is the cause, and nothing remains to do.')
            self.status(task, 'idle')
            self.cli('task', 'ready-for-review', task.id)
            return task
        head = f'{number:040x}'
        self.set_pr(task, number, head=head, body=skill.GOOD_PROOF.format(head=head),
                    files=['Sources/App/SidebarView.swift', 'Tests/App/SidebarViewTests.swift'])
        skill.publish_report(self, task, head)
        self.reply(task, 'The pull request is open and the verification report is in the Scratchpad.')
        skill.to_review(self, task)
        return task

    def row_of(self, task, kind):
        """The row of the coordinator's card for the task."""
        card, seen = self.card_in_turns(task.id, kind)
        self.check(f'the coordinator brings {task.title} as a {kind} card', card is not None, self.said(seen)[-2000:])
        require(card is not None, f'No {kind} card for {task.title}')
        row = f'toastty-waiting-row-{card["id"]}'
        wait_for(f'the row of {task.title}', lambda: self.ui.exists(row), timeout=60)
        return row

    def arrow(self, row):
        x, y, width, height = self.frame(row)
        return x + width - ARROW_INSET, y + height / 2

    def click_point(self, point):
        self.ui.ax('click-at', *point)
        time.sleep(0.6)

    def leave(self):
        """The pointer leaves the rows."""
        x, y, width, height = self.frame('toastty-mobile-transcript')
        self.ui.ax('move-at', x + width / 2, y + min(60, height / 2))
        time.sleep(0.3)

    def has_keyboard(self):
        return json.loads(self.ui.drive('focused', self.ui.pid) or '{}').get('identifier') == COMPOSER

    def rows_height(self):
        area, divider = self.frame(AREA), self.frame(DIVIDER)
        return area[3] - divider[3] if area and divider else None

    def drag_divider(self, by):
        x, y, width, height = self.frame(DIVIDER)
        self.ui.ax('drag', x + width / 2 - 60, y + height / 2, x + width / 2 - 60, y + height / 2 + by)
        time.sleep(0.8)

    def waiting_count(self):
        """How many rows still ask the user for something, as the rows' label
        says."""
        return next((count for count in range(30) if self.shows_label(
            '1 card waits for you' if count == 1 else f'{count} cards wait for you')), None)

    def show_count(self, count, timeout=60):
        label = '1 card waits for you' if count == 1 else f'{count} cards wait for you'
        wait_for(label, lambda: self.shows_label(label), timeout=timeout)

    def ready_together(self, titles):
        """Tasks with a pull request each that get ready while the coordinator
        works, so that it brings them as review cards of one message. Gives
        the tasks and their cards."""
        tasks = [self.create_task(title, status='working') for title in titles]
        for task, number in zip(tasks, range(31, 31 + len(tasks))):
            head = f'{number:040x}'
            self.set_pr(task, number, head=head, body=skill.GOOD_PROOF.format(head=head),
                        files=['Sources/App/ExportMenu.swift', 'Tests/App/ExportMenuTests.swift'])
            skill.publish_report(self, task, head)
            self.reply(task, 'The pull request is open and the verification report is in the Scratchpad.')
        self.wait_idle()
        self.ui.send_in_chat('Run `sleep 30` in your shell, then answer only: ready.')
        wait_for('the coordinator to work', lambda: self.coordinator().get('status') == 'working', timeout=60)
        for task in tasks:
            skill.to_review(self, task)
        turns = self.new_turns(minimum=2)

        def together(turns):
            for text in reversed([text for turn in turns for text in turn['texts']]):
                found = [card_for(cards_in(text), task.id, 'review') for task in tasks]
                if all(found):
                    return [cards[-1] for cards in found]
            return None

        deadline = time.time() + 600
        while together(turns) is None and time.time() < deadline:
            if all(card_for(cards_in(self.said(turns)), task.id, 'review') for task in tasks):
                # Apart: the user asks for them together, as a user can.
                turns += self.tell_in_chat('Show me ' + ' and '.join(t.title for t in tasks)
                                           + ' again, as review cards of one message.')
            else:
                turns += self.new_turns(wake=True, timeout=300)
        cards = together(turns)
        require(cards is not None, f'No message with the review cards of {titles}: {self.said(turns)[-2000:]}')
        return tasks, cards

    def user_messages(self):
        """The texts of the user's messages in the coordinator's transcript."""
        texts = []
        for record in question.transcript_records(self.folder):
            message = record.get('message') or {}
            if record.get('type') != 'user' or message.get('role') != 'user':
                continue
            content = message.get('content')
            if isinstance(content, str):
                texts.append(content)
            elif isinstance(content, list):
                texts += [part.get('text', '') for part in content if isinstance(part, dict) and part.get('type') == 'text']
        return texts

    def reply_from_row(self, row, reply_button, text):
        """Opens the row's card, presses its Reply and sends `text`. The row
        stays until the message goes: a click on Reply is no action yet."""
        self.click_point(self.arrow(row))
        wait_for('the open card', lambda: self.ui.exists(OPEN), timeout=30)
        reply_button()
        wait_for('the reply above the field', lambda: self.ui.exists('coordinator.chat.reply'), timeout=20)
        self.check(f'{row}: Reply alone keeps the row', self.ui.exists(row) and 'Replied' not in self.texts(row),
                   self.texts(AREA)[:600])
        excerpt = self.texts('coordinator.chat.reply')
        self.capture('reply-bar')
        self.ui.send_in_chat(text)
        return excerpt


def open_and_close(run, row, name):
    """The same point opens the card and closes it, and the field keeps the
    keyboard."""
    ui = run.ui
    ui.ax('focus', COMPOSER)
    wait_for('the field to have the keyboard', run.has_keyboard, timeout=15)
    before, point = run.frame(row), run.arrow(row)
    run.click_point(point)
    run.check(f'{name}: the arrow opens the card', ui.exists(OPEN), run.texts(AREA)[:800])
    after = run.frame(row)
    run.check(f'{name}: the row\'s arrow stays in its place', bool(after) and abs(after[1] - before[1]) < 1.5
              and abs(after[0] + after[2] - before[0] - before[2]) < 1.5, dict(before=before, after=after))
    run.check(f'{name}: the field keeps the keyboard', run.has_keyboard())
    run.capture(f'{name}-open')
    run.click_point(point)
    run.check(f'{name}: the same point closes the card', not ui.exists(OPEN), run.texts(AREA)[:800])
    run.check(f'{name}: the field still has the keyboard', run.has_keyboard())


def events_after(run, card_id):
    """How many events the coordinator's conversation has after the message
    with the card: text, tool calls and their results."""
    count = None
    for record in question.transcript_records(run.folder):
        content = (record.get('message') or {}).get('content')
        for part in content if isinstance(content, list) else []:
            if not isinstance(part, dict) or part.get('type') not in ('text', 'tool_use', 'tool_result'):
                continue
            if part['type'] == 'text' and '```toastty-cards' in part.get('text', '') and f'"{card_id}"' in part['text']:
                count = 0
            elif count is not None:
                count += 1
    return count or 0


def run_check(run):
    run.boot()
    if run.phone:
        # It builds for minutes beside the Mac's steps.
        run.phone.start()
    run.seed_policy(
        reviewing='- Any proof is good enough. Bring every ready task to me as a card, without asking it for more.',
        unblocking='- Wait for the user to answer task questions themselves.',
    )
    run.open_coordinator()
    direct = run.direct_session_started()
    require(direct == run.options.direct_session, 'The coordinator does not run the way the check asked for')
    ui = run.ui
    _, trust = ui.ax('status')
    require('trusted=true' in trust and 'locked=false' in trust,
            f'BLOCKED: the rows need Accessibility and an unlocked screen: {trust}')
    run.cli('coordinator', 'open')
    ui.activate()
    ui.dismiss_notice()
    run.check('no card waits: there are no rows', not ui.exists(AREA), run.texts(AREA))
    run.capture('no-card')

    # 1. One card, opened and closed.
    first = run.ready('Fix the unread dot', 22)
    first_row = run.row_of(first, 'review')
    run.show_count(1)
    run.check('the row names its pull request', 'PR #22' in run.texts(first_row), run.texts(first_row))
    run.capture('one-card')
    open_and_close(run, first_row, 'review')
    run.check('the clicks sent nothing to the task and merged nothing',
              run.messages(first) == [] and run.get(first).get('mergeRequestedAt') is None, run.messages(first))
    run.step('one card: its arrow opened and closed it')

    # 2. A question and a stopped task: three rows, the oldest the lowest.
    asks = run.create_task('Pick the mascot name', status='working')
    run.reply(asks, 'Which name?\n\nA: Toast\nB: Crumb\nC: Butter\n\nI suggest B.')
    question.ask_as_task(run, asks, '--question', 'Which mascot name: A: Toast, B: Crumb, or C: Butter?')
    run.status(asks, 'idle')
    asks_row = run.row_of(asks, 'question')
    stuck = run.create_silent_task('Share the mods site')
    stuck_row = run.row_of(stuck, 'stopped')
    run.show_count(3)
    tops = [run.frame(row)[1] for row in (stuck_row, asks_row, first_row)]
    run.check('the newest card is the top row and the oldest is the lowest', tops == sorted(tops), tops)
    run.capture('three-cards')
    open_and_close(run, asks_row, 'question')
    open_and_close(run, stuck_row, 'stopped')
    run.step('three cards wait', rows=run.texts(AREA)[:800])

    # 3. A card arrives while one is open and the user types.
    run.click_point(run.arrow(asks_row))
    ui.ax('focus', COMPOSER)
    ui.type('half a message')
    before = run.frame(asks_row)
    second = run.ready('Queue order on the phone', 23)
    second_row = run.row_of(second, 'review')
    after = run.frame(asks_row)
    run.check('a new card moves nothing: the open card\'s row is where it was', abs(after[1] - before[1]) < 1.5,
              dict(before=before, after=after))
    run.check('the open card stays open', ui.exists(OPEN))
    run.check('the field keeps the keyboard and its text', run.has_keyboard() and ui.value(COMPOSER) == 'half a message',
              ui.value(COMPOSER))
    run.check('the new card is the top row', run.frame(second_row)[1] < run.frame(stuck_row)[1])
    run.capture('new-card-while-one-is-open')
    run.click_point(run.arrow(asks_row))
    ui.ax('focus', COMPOSER)
    ui.ax('key', 'cmd-a')
    ui.ax('key', 'delete')
    run.leave()
    run.step('a card arrived while one was open')

    # 4. The second task also asks for a permission: a row above its review.
    run.status(second, 'working')
    question.ask_as_task(run, second, '--approval', '--question', question.APPROVAL_QUESTION)
    run.status(second, 'idle')
    request_row = f'toastty-waiting-row-request-{second.id.upper()}'
    wait_for('the permission request\'s row', lambda: ui.exists(request_row), timeout=60)
    run.leave()
    time.sleep(1)
    request, reviewed = run.frame(request_row), run.frame(second_row)
    run.check('the permission request is directly above the task\'s review',
              abs(request[1] + request[3] - reviewed[1]) < 4, dict(request=request, review=reviewed))
    run.check('no permission card stands above the field', not ui.exists('coordinator.task-approval'))
    run.capture('permission-request')
    run.click_point(run.arrow(request_row))
    run.check('the row opens the Permission card with its buttons',
              all(ui.exists(f'coordinator.task-approval.{b}') for b in ('approve', 'decline', 'reply')), run.texts(AREA)[:800])
    run.capture('permission-request-open')
    run.click('coordinator.task-approval.approve')
    wait_for('the answered row', lambda: 'Approved' in run.texts(AREA), timeout=30)
    wait_for('the approval at the task', lambda: any('[Toastty task answer]' in m['text'] for m in run.messages(second)), timeout=60)
    run.check('the answered request keeps its place under the pointer', ui.exists(request_row), run.texts(AREA)[:600])
    run.capture('permission-request-approved')
    run.leave()
    wait_for('the answered request to go', lambda: not ui.exists(request_row), timeout=15)
    run.step('the permission request was a row, and Approve went to the task')

    # 5. The user merges from the row's card, in the dock. It keeps its place.
    # The agent ends the turn that the approval started, so its prompt is open.
    run.status(second, 'working')
    time.sleep(1)
    run.status(second, 'idle')
    wait_for('the review to wait again', lambda: run.stage(second).startswith('needsYou'), timeout=60)
    run.show_in_dock(run.workspaces[0]['workspaceID'])
    wait_for('the rows in the dock', lambda: ui.exists(second_row), timeout=30)
    point = run.arrow(second_row)
    run.click_point(point)
    wait_for('the open card\'s Merge', lambda: 'Merge PR #23' in run.texts(OPEN), timeout=30)
    run.capture('dock-card-open')
    waiting = run.waiting_count()
    ui.ax('click-in', OPEN, 'Merge PR #23')

    def merge_requests():
        return sum('toastty-task-merge' in m['text'] for m in run.messages(second))

    wait_for('the merge request at the task', merge_requests, timeout=90)
    wait_for('the card to say that it merges', lambda: 'Merging PR #23' in run.texts(OPEN), timeout=30)
    run.check('Merge in the open card asks the task\'s agent once', merge_requests() == 1)
    # The merge is the user's action: the row asks nothing more at once, and
    # says so until the pointer leaves the rows.
    run.check('the review whose merge runs no longer waits: its open card says so',
              'Merging PR #23' in run.texts(OPEN) and run.waiting_count() == waiting - 1,
              dict(before=waiting, now=run.waiting_count(), card=run.texts(OPEN)[:300]))
    run.capture('merge-started')
    # The Tasks view covers the workspace for a moment, and not the dock.
    ui.ax('move-at', *point)
    run.update_pr(second, state='MERGED', mergedAt=skill.now_iso())
    wait_for('the answered row', lambda: 'PR #23 merged' in run.texts(AREA), timeout=90)
    time.sleep(3)
    run.check('the answered card keeps its place while the pointer is on the rows', ui.exists(second_row), run.texts(AREA)[:600])
    run.capture('answered-card')
    run.leave()
    wait_for('the answered card to go', lambda: not ui.exists(second_row), timeout=15)
    run.show_count(3)
    run.capture('answered-card-gone')
    run.step('the merged card kept its place until the pointer left')

    # 6. The user chooses in the full view, and sends from the row's card in
    # the dock.
    release = run.create_task('Pick the release name', status='working')
    run.reply(release, 'Which name?\n\nA: Ember\nB: Maple\nC: Cedar\n\nI suggest B.')
    question.ask_as_task(run, release, '--question', 'Which release name: A: Ember, B: Maple, or C: Cedar?')
    run.status(release, 'idle')
    release_row = run.row_of(release, 'question')
    run.cli('coordinator', 'open')
    choice = f'toastty-card-{release_row.removeprefix("toastty-waiting-row-")}-q0-c2'
    wait_for('the question in the full view', lambda: ui.exists(choice), timeout=60)
    run.press(choice)
    run.capture('chosen-in-the-full-view')
    run.show_in_dock(run.workspaces[0]['workspaceID'])
    wait_for('the question\'s row in the dock', lambda: ui.exists(release_row), timeout=30)
    run.click_point(run.arrow(release_row))
    wait_for('the open card\'s Send answer', lambda: 'Send answer' in run.texts(OPEN), timeout=30)
    run.capture('the-choice-in-the-docks-row')
    ui.ax('click-in', OPEN, 'Send answer')
    answered = run.wait_task(release, 'the card\'s answer', lambda t: next(iter(t.get('questionAnswers') or []), None))
    run.check('the row\'s card in the dock sends the choice of the full view', 'Cedar' in answered['answers'][0]['choice'],
              answered)
    wait_for('the answer at the task', lambda: any('Cedar' in m['text'] for m in run.messages(release)), timeout=60)
    run.cli('task', 'mark-done', release.id)
    run.leave()
    run.show_count(3)
    run.step('a choice of the full view went out from the dock\'s row', answer=answered)

    # 7. Eight cards, in the dock and in the full view, and the divider.
    more = [run.ready(f'Answer {word}') for word in ('one', 'two', 'three', 'four', 'five')]
    run.show_count(8, timeout=1200)
    run.leave()
    run.capture('eight-cards-dock')
    run.drag_divider(-60)
    dock = run.rows_height()
    run.capture('divider-dragged-dock')
    run.cli('coordinator', 'open')
    run.show_count(8)
    time.sleep(1)
    run.capture('eight-cards-full-view')
    automatic = run.rows_height()
    run.drag_divider(automatic - 62)
    lower = run.rows_height()
    run.check('the divider makes the rows lower: two are in view', abs(lower - 62) < 3, dict(automatic=automatic, lower=lower))
    run.click_point(run.arrow(first_row))
    run.check('the lowest rows stay in view: the oldest card opens from its place', 'Fix the unread dot' in run.texts(OPEN),
              run.texts(AREA)[:800])
    run.click_point(run.arrow(first_row))
    run.check('the dock has a height of its own', dock > lower + 60, dict(dock=dock, fullView=lower))
    run.capture('divider-dragged-full-view')
    run.step('eight cards wait', automatic=automatic, lower=lower, dock=dock)

    # 8. A relaunch with three cards, two of them before the newest page.
    for task in more:
        run.cli('task', 'mark-done', task.id)
    run.status(stuck, 'working')
    run.leave()
    run.show_count(2)
    turns = run.tell_in_chat('Call the Bash tool 120 times with the command `true`, 40 calls in each of 3 messages, '
                             'and do nothing else. It tests the chat. Then answer with one word.')
    run.step('a long turn', commands=sum(len(turn['commands']) for turn in turns))
    newest = run.ready('Newest change', 24)
    newest_row = run.row_of(newest, 'review')
    run.show_count(3)
    old = {row: events_after(run, row.removeprefix('toastty-waiting-row-')) for row in (first_row, asks_row)}
    run.check('two of the three cards are before the newest page of events', all(n > PAGE for n in old.values()), old)
    skill.coordinator_check.wait_for_layout(run.runtime_home, '"isCoordinator"')
    time.sleep(3)
    run.instance.kill()
    run.start_instance()
    ui = run.ui
    wait_for('the coordinator after the relaunch', lambda: run.coordinator().get('sessionID'), timeout=120)
    run.status(stuck, 'working')
    run.cli('coordinator', 'open')
    ui.activate()
    ui.dismiss_notice()
    wait_for('the rows after the relaunch', lambda: ui.exists(AREA), timeout=60)
    run.show_count(3)
    run.check('after the relaunch the rows have their dragged height', abs(run.rows_height() - lower) < 3
              and '1 more' in run.texts(AREA), dict(now=run.rows_height(), before=lower, texts=run.texts(AREA)[:300]))
    run.capture('relaunch-dragged-height')
    run.drag_divider(-40)
    run.check('after the relaunch each of the three cards has its row',
              all(ui.exists(row) for row in (first_row, asks_row, newest_row)), run.texts(AREA)[:800])
    run.capture('relaunch-three-cards')
    run.click_point(run.arrow(first_row))
    card_id = first_row.removeprefix('toastty-waiting-row-')
    wait_for('Show in chat', lambda: ui.exists(f'toastty-card-{card_id}-show-in-chat'), timeout=60)
    run.click(f'toastty-card-{card_id}-show-in-chat')
    time.sleep(2.5)
    transcript, card = run.frame('toastty-mobile-transcript'), run.frame(f'toastty-card-{card_id}')
    run.check('Show in chat scrolls to the old card and closes the row\'s card',
              not ui.exists(OPEN) and bool(transcript and card)
              and transcript[1] - 4 <= card[1] <= transcript[1] + transcript[3] * 0.6, dict(transcript=transcript, card=card))
    run.capture('show-in-chat')
    run.step('the relaunch kept the cards and the height')

    # 9. A reply ends its card's row: on one of two review cards of one
    # message, and on a task's permission request.
    replies(run, (first_row, asks_row, newest_row))


def replies(run, others):
    """Reply on one card of a message with two, and on a permission request:
    each row leaves once the reply is sent, and stays away after a
    relaunch. `others` are rows that wait all along."""
    ui = run.ui
    run.leave()
    waiting = run.waiting_count()
    (left, right), (left_card, right_card) = run.ready_together(['Split the export menu', 'Sort the export menu'])
    left_row, right_row = (f'toastty-waiting-row-{card["id"]}' for card in (left_card, right_card))
    wait_for('the rows of both reviews', lambda: ui.exists(left_row) and ui.exists(right_row), timeout=60)
    run.leave()
    run.show_count(waiting + 2)
    # Step 8 made the rows low: the newest, at the top, would need a scroll.
    run.drag_divider(-(max(0, 31 * (waiting + 3) - run.rows_height()) + 20))
    area, row = run.frame(AREA), run.frame(right_row)
    require(area and row and row[1] >= area[1], f'The newest row is out of view: {area} {row}')
    run.capture('two-reviews-of-one-message')

    excerpt = run.reply_from_row(right_row, lambda: ui.ax('click-in', OPEN, 'Reply'),
                                 'Hold this one until the other merges. No new card for it, please.')
    wait_for('the replied row', lambda: 'Replied' in run.texts(AREA) or not ui.exists(right_row), timeout=30)
    run.check('the replied row says so while the pointer is on the rows', 'Replied' in run.texts(AREA),
              run.texts(AREA)[:800], required=False)
    run.check('only the card that got the reply leaves', ui.exists(left_row) and run.waiting_count() == waiting + 1,
              run.texts(AREA)[:800])
    run.capture('reply-sent')
    sent = f'> Review card for [{right.title}](toastty://task/{right.id})'.upper()
    wait_for('the reply in the coordinator\'s transcript', lambda: any(sent in m.upper() for m in run.user_messages()),
             timeout=120)
    reply = next(m for m in run.user_messages() if sent in m.upper())
    quote = quoted_text(reply)
    run.check('the reply quotes the card, not the whole message', quote_names_card(quote, right, right_card), reply[:800])
    run.check('the reply bar named the card', f'Review card for {right.title}' in excerpt
              and 'toastty-cards' not in excerpt, excerpt)
    run.leave()
    wait_for('the replied row to go', lambda: not ui.exists(right_row), timeout=15)
    run.check('the other card of the message still waits', ui.exists(left_row), run.texts(AREA)[:800])
    run.capture('reply-row-gone')

    # A click on the reply's quote shows the card's message.
    run.wait_idle()
    run.cli('coordinator', 'open')
    ui.activate()
    quotes = 'toastty-transcript-reply-quote'
    wait_for('the reply\'s quote in the chat', lambda: ui.exists(quotes), timeout=60)
    run.click(quotes)
    time.sleep(2)
    transcript, card = run.frame('toastty-mobile-transcript'), run.frame(f'toastty-card-{right_card["id"]}')
    run.check('a click on the card\'s quote shows its message', bool(transcript and card)
              and transcript[1] - 4 <= card[1] <= transcript[1] + transcript[3], dict(transcript=transcript, card=card))
    run.capture('reply-quote-shows-the-card')
    turns_card = card_for(cards_in(run.said(run.turns()[run.seen_turns:])), right.id, 'review')
    run.step('the coordinator\'s answer to the reply', newCard=bool(turns_card))
    run.check('the coordinator\'s answer brings no row back', turns_card or not ui.exists(right_row),
              run.texts(AREA)[:600], required=False)

    # A reply on a task's permission request ends its row too.
    asker = run.create_task('Remove old worktrees', status='working')
    question.ask_as_task(run, asker, '--approval', '--question', question.APPROVAL_QUESTION)
    run.status(asker, 'idle')
    request_row = f'toastty-waiting-row-request-{asker.id.upper()}'
    wait_for('the permission request\'s row', lambda: ui.exists(request_row), timeout=60)
    run.leave()
    run.capture('permission-request-to-reply')
    run.reply_from_row(request_row, lambda: run.click('coordinator.task-approval.reply'),
                       'Keep that worktree for now; I still need its branch.')
    wait_for('the replied request', lambda: not ui.exists(request_row) or 'Replied' in run.texts(request_row), timeout=60)
    run.capture('permission-request-replied')
    run.leave()
    wait_for('the replied request to go', lambda: not ui.exists(request_row), timeout=15)
    record = run.get(asker)
    run.check('the task still asks: the request stays open in its space', bool(record.get('replyRequest')),
              json.dumps(record.get('replyRequest'))[:600])
    run.step('a reply ended each row', reply=reply[:400])

    if run.phone:
        phone_rows(run, right_card, left_card)

    # 9b. Archive Task… on a card with only Reply ends its row too.
    archived_row = archive_from_row(run)

    # 10. After a relaunch, the rows that got a reply stay away.
    run.wait_idle()
    skill.coordinator_check.wait_for_layout(run.runtime_home, '"isCoordinator"')
    time.sleep(3)
    run.instance.kill()
    run.start_instance()
    ui = run.ui
    wait_for('the coordinator after the relaunch', lambda: run.coordinator().get('sessionID'), timeout=120)
    run.cli('coordinator', 'open')
    ui.activate()
    ui.dismiss_notice()
    wait_for('the rows after the relaunch', lambda: ui.exists(left_row), timeout=90)
    time.sleep(3)
    run.check('after a relaunch, the rows that got a reply stay away',
              not ui.exists(right_row) and not ui.exists(request_row) and not ui.exists(archived_row)
              and ui.exists(left_row)
              and all(ui.exists(row) for row in others), run.texts(AREA)[:800])
    run.capture('relaunch-after-replies')
    run.step('the replied rows stayed away after a relaunch')


def archive_from_row(run):
    """A task with no pull request works again after its card came, so its
    card has only Reply and Archive Task…. Archive Task… on the row's card,
    then Archive in the archive's question: the task is archived, and its
    row ends with "Archived" and leaves. Gives the row."""
    ui = run.ui
    run.leave()
    waiting = run.waiting_count()
    task = run.ready('Assess the search API options')
    row = run.row_of(task, 'review')
    run.status(task, 'working')
    run.leave()
    run.show_count(waiting + 1)
    area, frame = run.frame(AREA), run.frame(row)
    require(area and frame and frame[1] >= area[1], f'The archive\'s row is out of view: {area} {frame}')
    run.click_point(run.arrow(row))
    wait_for('Archive Task… on the row\'s card',
             lambda: ui.exists(OPEN) and 'Archive Task…' in run.texts(OPEN), timeout=60)
    opened = run.texts(OPEN)
    run.check('the row\'s card has Reply and Archive Task…', 'Reply' in opened, opened[:800])
    run.capture('archive-task-row-card')

    before = ui.has_label('Cancel')
    ui.ax('click-in', OPEN, 'Archive Task…')
    try:
        asked = wait_for('the archive\'s question', lambda: ui.has_label('Cancel'), timeout=30)
    except AssertionError:
        asked = False
    time.sleep(1)
    run.still('archive-task-question')
    ui.ax('key', 'return')
    time.sleep(1)
    run.check('Archive Task… asks the archive\'s own question first', bool(asked) and not before)
    try:
        archived = run.wait_task(task, 'archived', lambda t: t.get('archivedAt'), timeout=60)
    except AssertionError:
        archived = None
    run.check('Archive archives the card\'s task', bool(archived), run.stage(task))
    wait_for('the archived row', lambda: 'Archived' in run.texts(AREA) or not ui.exists(row), timeout=30)
    ended = run.texts(AREA)
    run.check('the row ends with "Archived" while the pointer is on the rows', 'Archived' in ended, ended[:800])
    run.capture('archive-task-row-archived')
    run.leave()
    wait_for('the archived row to go', lambda: not ui.exists(row), timeout=15)
    run.check('the archived row left, and the others wait', run.waiting_count() == waiting, run.texts(AREA)[:800])
    run.capture('archive-task-row-gone')
    run.step('Archive Task… ended its row with "Archived"', ended=ended[:400], stage=run.stage(task))
    return row


def quoted_text(reply):
    """The quote of a reply as Toastty typed it: the lines that its first
    line counts, without their `> `."""
    lines = reply.strip().splitlines()
    start = next((i for i, line in enumerate(lines) if line.startswith('[Toastty] Reply from the user')), None)
    if start is None:
        return ''
    count = int(lines[start].rsplit(', ', 1)[1].split()[0])
    return '\n'.join(line[2:] if line.startswith('> ') else '' for line in lines[start + 1:start + 1 + count])


def quote_names_card(quote, task, card):
    """The quote is the card's quote: its kind, its task as a link, and its
    own words, and nothing of the message around it. The coordinator's
    words on two cards can be alike, so the task's link decides."""
    head = f'Review card for [{task.title}](toastty://task/{task.id})'.upper()
    words = ' '.join(card['text'].split())
    return (quote.upper().startswith(head) and ' '.join(quote.split()).endswith(words)
            and 'toastty-cards' not in quote and quote.count('toastty://task/') <= 1 + card['text'].count('toastty://task/'))


def phone_rows(run, replied, waits):
    """The phone, which reads the Mac's list of cards: the card that got the
    Mac's reply has no row there, and the other card has one."""
    listed = run.phone.call('GET', '/api/coordinator.card_messages')
    named = {card for message in listed.get('messages', []) for card in message.get('repliedCardIDs') or []}
    run.check('the Mac\'s list of cards names the card that got a reply', replied['id'] in named
              and waits['id'] not in named, json.dumps(listed)[:800])
    run.phone.open_coordinator()
    row = f'toastty-waiting-row-{replied["id"]}'
    run.phone.wait(f'toastty-waiting-row-{waits["id"]}', timeout=120)
    run.phone.shot('phone-rows-after-the-macs-reply')
    run.check('the phone has no row for the card that got the Mac\'s reply', not run.phone.exists(row),
              run.phone.texts('toastty-waiting-cards')[:800])


def main():
    stopped.run_check = run_check
    stopped.Run = Run
    stopped.NAME = NAME
    stopped.__file__ = __file__
    stopped.__doc__ = __doc__

    def add_arguments(parser):
        parser.add_argument('--phone', action='store_true', help='pair an iPhone simulator and check its rows')

    def finish(run):
        if run.phone:
            run.phone.stop()

    stopped.main(add_arguments=add_arguments, finish=finish)


if __name__ == '__main__':
    main()
