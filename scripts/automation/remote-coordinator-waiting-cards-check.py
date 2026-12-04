#!/usr/bin/env python3
"""Check the rows of cards that wait for the user, above the coordinator
chat's message field, through the real UI, with the real Claude CLI as the
coordinator and its shipped instructions.

Run through scripts/remote/validate.sh --require-remote --validation-command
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
- Show in chat scrolls the chat to such an old card.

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
review, quick, skill = stopped.review, stopped.quick, stopped.skill
require, wait_for = skill.require, skill.wait_for


class Run(stopped.Run):
    def __init__(self, options, artifacts, bundle, claude):
        super().__init__(options, artifacts, bundle, claude)
        self.name = 'waiting-cards'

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

    def show_count(self, count, timeout=60):
        label = '1 card waits for you' if count == 1 else f'{count} cards wait for you'
        wait_for(label, lambda: self.shows_label(label), timeout=timeout)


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
    ui.ax('click-in', OPEN, 'Merge PR #23')

    def merge_requests():
        return sum('toastty-task-merge' in m['text'] for m in run.messages(second))

    wait_for('the merge request at the task', merge_requests, timeout=90)
    wait_for('the card to say that it merges', lambda: 'Merging PR #23' in run.texts(OPEN), timeout=30)
    run.check('Merge in the open card asks the task\'s agent once', merge_requests() == 1)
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


def main():
    stopped.run_check = run_check
    stopped.Run = Run
    stopped.NAME = NAME
    stopped.__file__ = __file__
    stopped.__doc__ = __doc__
    stopped.main()


if __name__ == '__main__':
    main()
