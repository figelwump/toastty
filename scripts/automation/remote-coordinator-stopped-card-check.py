#!/usr/bin/env python3
"""Check the coordinator's stopped cards, note rows and the count of cards
that wait, through the real UI, with the real Claude CLI as the coordinator
and its shipped instructions.

Run through scripts/remote/validate.sh --host mini --validation-command
'python3 scripts/automation/remote-coordinator-stopped-card-check.py --gui-session'.
Add --direct-session to run the coordinator's Claude Code as a direct
session (TOASTTY_COORDINATOR_CLAUDE_DIRECT_SESSION=1) instead of in its
terminal. The run uses subscription usage and takes about 15 minutes. It
needs the remote Mac's screen unlocked.

The check reuses the setup of remote-coordinator-review-card-check.py: its
own instance of the wrapper's build, with a throwaway runtime home and user
home; the coordinator is the real, authenticated Claude CLI; the tasks'
agents are fakes that record what they read; GitHub is a fake `gh`. It does
not touch the installed app.

Three tasks: one whose agent never starts its first prompt, one with an open
pull request and good proof, and one that the user asks the coordinator for.
The check proves from Claude's transcript, the task records and the chat's
own Accessibility tree that:
- the coordinator brings the task that did not start as a valid `stopped`
  card, and the ready task as a `review` card;
- the chat draws the stopped card with its reason and Show Terminal, and no
  block data;
- the rows above the message field say that two cards wait, and Show in chat
  in the stopped card's row scrolls the chat to that card;
- the coordinator reports the new task in the text of its message, with no
  `note` card: the task's link, project, agent, model and effort, which the
  chat draws as text, not as a collapsed line;
- a correction that the user asks the coordinator to pass on to that task
  comes as a `note` card or as a sentence with the task's link; a note draws
  as one line that opens to its text, and the line stays after the task is
  done;
- Show Terminal opens the stopped task's space, with the chat in the dock,
  which draws the same cards, and the terminal of the agent that did not
  start has the focus;
- when the task's agent starts, the stopped card closes to one line,
  "Resolved", and the count says that one card waits;
- a task whose setup fails (its create_hook fails at once until the
  "network" comes back) gets one retry from the coordinator; after the second
  failure the coordinator brings a stopped card with Retry Setup, and the count says
  two; Retry Setup on the Mac passes the setup, closes the card and the
  count says one again;
- a release task reports its tag with `task release-complete`; the
  coordinator brings a `released` card, which shows the tag and waits for
  nothing;
- after a relaunch, the chat draws the same lines, the released card and
  the same count;
- when the ready task's pull request merges, its card closes and the count
  goes away.

Evidence goes to the artifacts directory under
remote-coordinator-stopped-card-check: result.json, the app log, Claude's
transcripts, the task agents' events and, when the build can capture its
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
NAME = 'remote-coordinator-stopped-card-check'


def load(name, file):
    spec = importlib.util.spec_from_file_location(name, HERE / file)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


review = load('review_card_check', 'remote-coordinator-review-card-check.py')
quick, skill = review.quick, review.skill
require, wait_for = skill.require, skill.wait_for
cards_in, CARD_ID, UUID_FORM = review.cards_in, review.CARD_ID, review.UUID_FORM
WAITING = 'toastty-waiting-cards'
# The outline that marks the card the chat scrolled to reaches 3 pt past
# the card's own frame (ToasttyMessageCards.swift: stroke 3, padding -1.5).
MARK = 3


def say(*parts):
    print(f'[{NAME}]', *parts, flush=True)


class Run(review.Run):
    """The review card check's instance and drivers, under this check's
    name."""

    def __init__(self, options, artifacts, bundle, claude):
        skill.Run.__init__(self, 'stopped-card', 1, options, artifacts, bundle, claude)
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
            # It fails at once, also after the coordinator's retry: the task
            # is back in the stage it had within Toastty's settle time (3 s),
            # and the second failure must still reach the coordinator.
            hook = f'test -f {marker} || {{ echo "tuist install: the network is unreachable" >&2; exit 1; }}'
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

    def card_in_turns(self, task_id, kind, timeout=600):
        """The coordinator's card of `kind` for the task, from its turns
        until one has it: Toastty can wake it more than once for one
        change."""
        deadline = time.time() + timeout
        seen = []
        while time.time() < deadline:
            try:
                turns = self.new_turns(timeout=max(30, int(deadline - time.time())))
            except AssertionError:
                break
            seen.extend(turns)
            found = card_for(cards_in(self.said(turns)), task_id, kind)
            if found:
                return found[-1], seen
        return None, seen

    def create_silent_task(self, title):
        """A task whose agent starts and never reports a status, as an agent
        that waits for a login or a folder-trust answer in its terminal."""
        record = self.cli('task', 'create', title, '--root', str(self.project('app')), '--wait', '--timeout', '120')
        require(record['setup']['state'] == 'started', f'The task did not start: {record}')
        task = skill.Task(self, record, 'app')
        self.tasks.append(task)
        wait_for(f'the agent of {title}', lambda: self.agent_start(task.session), timeout=60)
        return task

    def shows_label(self, prefix):
        """Whether an element's label starts with `prefix`."""
        return self.ui.has_label(prefix)

    def frame(self, identifier):
        code, output = self.ui.ax('frame', identifier, check=False)
        return tuple(map(float, output.split())) if code == 0 else None

    def show_in_chat(self, card_id):
        """Opens the card from its row above the message field and scrolls the
        chat to it."""
        # macOS can report an error for a press that worked: the row redraws.
        self.ui.ax('press', f'toastty-waiting-row-{card_id}', check=False)
        wait_for('Show in chat', lambda: self.ui.exists(f'toastty-card-{card_id}-show-in-chat'), timeout=20)
        self.ui.ax('press', f'toastty-card-{card_id}-show-in-chat')
        time.sleep(1.5)

    def tell_in_chat(self, text):
        """The user's message, typed into the chat's composer."""
        self.wait_idle()
        self.ui.send_in_chat(text)
        return self.new_turns(wake=False)


def card_for(cards, task, kind):
    return [card for card in cards if str(card.get('task', '')).upper() == task.upper() and card.get('kind') == kind]


def valid(card, kind):
    return bool(CARD_ID.match(card.get('id', '')) and UUID_FORM.match(str(card.get('task', '')))
                and card.get('kind') == kind and isinstance(card.get('text'), str) and card['text'].strip())


def run_check(run):
    run.boot()
    # A project that releases, apart from the tasks' project, and one whose
    # setup fails until its network comes back.
    run.project('shipping', release=True)
    hooked, network_up = run.failing_project('hooked')
    # The check is about the cards, not about how strictly the coordinator
    # judges the fake task's proof.
    run.seed_policy(reviewing='- Any proof is good enough. Bring every ready task to me without asking it for more.')
    run.open_coordinator()
    direct = run.direct_session_started()
    run.check('the coordinator runs as a direct session' if run.options.direct_session
              else 'the coordinator runs in its terminal', direct == run.options.direct_session, direct)
    require(direct == run.options.direct_session, 'The coordinator does not run the way the check asked for')
    run.step('the coordinator runs', directSession=direct, status=run.coordinator())

    # 1. A task whose agent never starts its first prompt: Toastty says it
    # may wait in its terminal, and the coordinator tells the user with a
    # stopped card.
    stuck = run.create_silent_task('Share the mods site')
    run.wait_task(stuck, 'did not start', lambda t: t['stage'].get('attention') == 'startWaitsInTerminal', timeout=180)
    turns = run.new_turns(wake=True)
    said = run.said(turns)
    stopped = card_for(cards_in(said), stuck.id, 'stopped')
    run.check('the coordinator brings the task that did not start as a stopped card', len(stopped) == 1, said[-2500:])
    require(len(stopped) == 1, f'No stopped card for the task that did not start: {said[-2500:]}')
    run.check('the stopped card is valid: an ID of one word, the task ID, the kind and its own text',
              valid(stopped[0], 'stopped'), stopped[0])
    run.check('nothing is sent to the task that did not start: only its terminal can answer',
              run.messages(stuck) == [], run.messages(stuck))
    stopped_prefix = f'toastty-card-{stopped[0]["id"]}'
    run.step('the coordinator brought the stopped task as a card', card=stopped[0], said=said[-1500:])

    # 2. A ready task comes as a review card, after the stopped one.
    ready = run.create_task('Fix the unread dot', status='working')
    head = f'{0xabc:040x}'
    run.set_pr(ready, 22, head=head, body=skill.GOOD_PROOF.format(head=head),
               files=['Sources/App/SidebarView.swift', 'Tests/App/SidebarViewTests.swift'])
    skill.publish_report(run, ready, head)
    run.reply(ready, 'The pull request is open and the verification report is in the Scratchpad.')
    skill.to_review(run, ready)
    turns = run.new_turns(wake=True)
    said = run.said(turns)
    reviews = card_for(cards_in(said), ready.id, 'review')
    run.check('the coordinator brings the ready task as a review card', len(reviews) == 1, said[-2500:])
    require(len(reviews) == 1, f'No review card for the ready task: {said[-2500:]}')
    review_prefix = f'toastty-card-{reviews[0]["id"]}'
    run.step('the coordinator brought the ready task as a review card', card=reviews[0])

    # 3. The chat draws the stopped card and the count.
    ui = run.ui
    _, trust = ui.ax('status')
    require('trusted=true' in trust and 'locked=false' in trust,
            f'BLOCKED: the cards need Accessibility and an unlocked screen: {trust}')
    run.cli('coordinator', 'open')
    ui.activate()
    ui.dismiss_notice()
    wait_for('the stopped card\'s Show Terminal', lambda: ui.exists(f'{stopped_prefix}-terminal'), timeout=60)
    reason = run.texts(f'{stopped_prefix}-stop-reason')
    run.check('the stopped card says why, from the task\'s record', 'Did not start' in reason, run.texts(stopped_prefix)[:600])
    run.check('the stopped card has Reply and no task action: only the terminal answers',
              ui.exists(f'{stopped_prefix}-reply')
              and not any(ui.exists(f'{stopped_prefix}-{part}') for part in ('retry', 'clean-up', 'archive', 'merge')),
              run.texts(stopped_prefix)[:600])
    chat = ui.chat()
    run.check('the chat shows the cards, not the block\'s data', '"kind"' not in chat and '```toastty-cards' not in chat,
              chat[-1500:])
    wait_for('the count of cards that wait', lambda: ui.exists(WAITING), timeout=30)
    run.check('the count says that two cards wait', run.shows_label('2 cards wait for you'), run.texts(WAITING))
    run.capture('stopped-and-review-cards-full-view')
    run.step('the full view draws the stopped card and the count', card=run.texts(stopped_prefix)[:800])

    # 4. The stopped card's row shows the card in the chat.
    run.show_in_chat(stopped[0]['id'])
    transcript = run.frame('toastty-mobile-transcript')
    card = run.frame(stopped_prefix)
    shown = bool(transcript and card and transcript[1] - MARK <= card[1] <= transcript[1] + transcript[3] / 2)
    run.check('Show in chat in the card\'s row shows the card, near the chat\'s top', shown,
              dict(transcript=transcript, card=card))
    run.capture('row-shows-the-card-in-the-chat')
    run.step('the row showed the card in the chat', transcript=transcript, card=card)

    # 5. A task that the user asks for comes as text in the message, with no
    # note card: its link (the chat's chip), project, agent, model and
    # effort, not collapsed.
    before = {t['taskID'] for t in run.cli('task', 'list')['tasks']}
    turns = run.tell_in_chat('New task in app: fix "instalation" in the README. Use Claude Code with Opus 5.5 at high.')
    said = run.said(turns)
    created = skill.created_since(run, before)
    run.check('the coordinator creates the task', len(created) == 1, created)
    require(len(created) == 1, f'The coordinator made no task: {said[-2000:]}')
    new_id = created[0]['taskID']
    new_title = created[0]['title']
    # Its fake agent reports no status: without one, Toastty would call it a
    # start that waits in its terminal after 60 s, and bring a stopped card.
    # Idle, not working: a message to a working agent waits for its turn's end.
    new_task = skill.Task(run, wait_for('the new task to start', lambda: (lambda r: r if r['setup']['state'] == 'started' else None)(
        run.cli('task', 'get', new_id)), timeout=120), 'app')
    run.tasks.append(new_task)
    wait_for('the new task\'s agent', lambda: run.agent_start(new_task.session), timeout=60)
    run.status(new_task, 'idle')
    run.check('the coordinator sends no note card for the new task', card_for(cards_in(said), new_id, 'note') == [],
              said[-2000:])
    text = said.split('```toastty-cards')[0]
    run.check('the message\'s text has the task\'s link, project, agent, model and effort',
              f'toastty://task/{new_id}'.lower() in text.lower() and re.search(r'\bapp\b', text)
              and re.search(r'claude', text, re.I) and re.search(r'opus', text, re.I) and re.search(r'\bhigh\b', text)
              and re.search(r'started|created', text), text[-2000:])
    wait_for('the new task\'s message in the chat', lambda: new_title in ui.chat(), timeout=60)
    chat = ui.chat()
    run.check('the chat draws the facts as text, not as a collapsed line',
              new_title in chat and re.search(r'opus', chat[chat.rfind(new_title):], re.I) is not None, chat[-1500:])
    run.capture('new-task-message')
    run.still('new-task-message')
    run.step('the new task came as text in the message', said=text[-1500:])

    # 5b. A correction that the coordinator passes on to the new task comes
    # as a note (one line, which opens to the coordinator's text) or as a
    # sentence with the task's link. Its first prompt made the fake agent
    # busy; idle again, it takes the correction at once.
    run.status(new_task, 'idle')
    turns = run.tell_in_chat(f'Tell [{new_title}](toastty://task/{new_id}) to also fix "recieve" in the same README.')
    said = run.said(turns)
    deadline = time.time() + 60
    while time.time() < deadline and not any('recieve' in m.get('text', '') for m in run.messages(new_task)):
        time.sleep(1)
    run.check('the coordinator passes the correction on to the task',
              any('recieve' in m.get('text', '') for m in run.messages(new_task)),
              [m.get('text', '')[:200] for m in run.messages(new_task)])
    notes = card_for(cards_in(said), new_id, 'note')
    form = 'note' if notes else 'text' if f'toastty://task/{new_id}'.lower() in said.split('```toastty-cards')[0].lower() else None
    run.check('the coordinator reports the correction, as a note or as text with the task\'s link', form is not None,
              said[-2000:])
    run.step('the correction came as', form=form, said=said[-1500:])
    if notes:
        run.check('the correction\'s note is valid', len(notes) == 1 and valid(notes[0], 'note'), notes)
        note_prefix = f'toastty-card-{notes[0]["id"]}'
        wait_for('the note\'s line', lambda: ui.exists(f'{note_prefix}-note'), timeout=60)
        line = run.texts(f'{note_prefix}-note')
        run.check('the note draws as one line with its words', line.strip() != '', line)
        run.check('the note waits for nothing: the count still says two', run.shows_label('2 cards wait for you'),
                  run.texts(WAITING))
        run.click(f'{note_prefix}-toggle')
        time.sleep(0.8)
        run.capture('note-open')
        run.step('the note drew as a line and opened', card=notes[0], line=line, open=run.texts(note_prefix)[:800])
    # The task finishes: the note's line stays, with the task's stage.
    done = run.run_cli('task', 'mark-done', new_id)
    run.check('the new task is marked done', done.returncode == 0, done.stdout + done.stderr, required=False)
    if notes:
        time.sleep(2)
        run.check('the note stays a line after its task is done', ui.exists(f'{note_prefix}-note'),
                  run.texts(note_prefix)[:600])
        run.capture('note-after-done')
        run.step('the finished task\'s note stays', task=new_title)

    # 6. Show Terminal opens the stopped task's space, with the chat in the
    # dock, which draws the same cards. Later messages pushed the card up:
    # its row brings it back.
    run.show_in_chat(stopped[0]['id'])
    card = run.frame(stopped_prefix)
    transcript = run.frame('toastty-mobile-transcript')
    run.check('after more messages, the row shows the stopped card in the chat again',
              bool(transcript and card and transcript[1] - MARK <= card[1] <= transcript[1] + transcript[3] / 2),
              dict(transcript=transcript, card=card))
    run.capture('row-shows-the-card-again')
    ui.ax('press', f'{stopped_prefix}-terminal')
    wait_for('the stopped task\'s space', lambda: run.selected_workspace() == stuck.space, timeout=20)
    wait_for('the chat in the dock', lambda: ui.exists('coordinator.dock'), timeout=20)
    wait_for('the stopped card in the dock', lambda: ui.exists(f'{stopped_prefix}-terminal'), timeout=30)
    run.check('the dock draws the count too', ui.exists(WAITING), run.texts(WAITING))
    agent_panel = run.get(stuck)['agentState'].get('panelID')
    focused = run.instance.query('workspace.snapshot', workspaceID=stuck.space).get('focusedPanelID')
    run.check('Show Terminal focuses the terminal of the agent that did not start',
              agent_panel is not None and focused == agent_panel, dict(agentPanel=agent_panel, focused=focused))
    run.capture('stopped-card-dock')
    run.step('Show Terminal opened the task\'s space; the dock draws the card')

    # 7. The agent starts: the stopped card closes, and one card waits.
    run.status(stuck, 'working')
    wait_for('the stopped card to close', lambda: ui.exists(f'{stopped_prefix}-closed'), timeout=60)
    closed = run.texts(f'{stopped_prefix}-closed') or run.texts(stopped_prefix)
    run.check('the stopped card closes to "Resolved"', 'Resolved' in closed, closed)
    run.check('the closed card has no buttons', not any(ui.exists(f'{stopped_prefix}-{part}')
                                                       for part in ('terminal', 'reply', 'retry')), run.texts(stopped_prefix))
    wait_for('the count to drop', lambda: run.shows_label('1 card waits for you'), timeout=30)
    run.capture('stopped-card-resolved')
    run.step('the task started; its card closed', closed=closed, stage=run.stage(stuck))

    # 7b. A setup that fails twice: the coordinator retries once, then
    # brings a stopped card with Retry Setup, which the user clicks.
    run.cli('coordinator', 'open')
    ui.activate()
    created = run.cli('task', 'create', 'Composer blank line', '--root', str(hooked), '--start-work')
    failing = skill.Task(run, dict(taskID=created['taskID'], title='Composer blank line',
                                   setup=dict(taskSpaceWorkspaceID=None, sessionID=None)), 'hooked')
    run.wait_task(failing, 'a failed setup', lambda t: t['stage'].get('attention') == 'setupFailed', timeout=120)
    retry_card, turns = run.card_in_turns(failing.id, 'stopped')
    commands = [command for turn in turns for command in turn['commands']]
    run.check('the coordinator retries the failed setup once itself',
              sum('task retry' in command for command in commands) == 1, commands[-20:], required=False)
    run.check('after its one retry, the coordinator brings the failed setup as a stopped card',
              retry_card is not None and valid(retry_card, 'stopped'), run.said(turns)[-2500:])
    require(retry_card is not None, f'No stopped card for the failed setup: {run.said(turns)[-2500:]}')
    retry_prefix = f'toastty-card-{retry_card["id"]}'
    run.cli('coordinator', 'open')
    ui.activate()
    wait_for('the stopped card\'s Retry Setup', lambda: ui.exists(f'{retry_prefix}-retry'), timeout=60)
    run.check('the stopped card says that the setup failed', 'Setup failed' in run.texts(f'{retry_prefix}-stop-reason'),
              run.texts(retry_prefix)[:600])
    wait_for('the count to say two', lambda: run.shows_label('2 cards wait for you'), timeout=30)
    run.capture('stopped-card-retry-setup')
    network_up.write_text('up\n')
    ui.ax('press', f'{retry_prefix}-retry')
    record = run.wait_task(failing, 'a setup that passes', lambda t: t['setup']['state'] == 'started', timeout=120)
    run.check('Retry Setup on the card retries the task\'s setup, which passes', bool(record), run.stage(failing))
    # Its fake agent reports no status: without one, Toastty would call it
    # a start that waits in its terminal after 60 s.
    wait_for('the retried task\'s agent', lambda: run.agent_start(run.session_of(failing)), timeout=60)
    run.status(failing, 'idle')
    wait_for('the retried card to close', lambda: ui.exists(f'{retry_prefix}-closed'), timeout=60)
    run.check('the retried card closes to "Resolved"', 'Resolved' in run.texts(f'{retry_prefix}-closed'),
              run.texts(retry_prefix))
    wait_for('the count to say one again', lambda: run.shows_label('1 card waits for you'), timeout=30)
    run.capture('stopped-card-retried')
    run.step('Retry Setup passed the setup and closed the card', stage=run.stage(failing))

    # 7c. A release reports its tag: a released card, which waits for
    # nothing.
    shipping_task = run.create_task('Prepare the release notes', project='shipping', done=True)
    release = run.cli('task', 'release', '--workspace', run.get(shipping_task)['workspaceID'])

    def release_started():
        found = run.cli('task', 'get', release['taskID'])
        return found if found['setup']['state'] == 'started' else None

    release_task = skill.Task(run, wait_for('the release task to start', release_started, timeout=90), 'shipping')
    run.tasks.append(release_task)
    wait_for('the release agent', lambda: run.agent_start(release_task.session), timeout=30)
    shipping = run.project('shipping')
    subprocess.run(['git', '-C', str(shipping), 'tag', 'v0.10.1'], check=True, capture_output=True)
    subprocess.run(['git', '-C', str(shipping), 'push', '-q', 'origin', 'v0.10.1'], check=True, capture_output=True)
    report = run.root / 'release-report.json'
    report.write_text(json.dumps(dict(tags=[dict(tag='v0.10.1', taskIDs=[])])))
    agent = run.get(release_task)['agentState']
    done = subprocess.run([str(run.cli_path), '--json', 'task', 'release-complete', '--text-file', str(report)],
                          env=dict(run.environment, TOASTTY_SESSION_ID=agent['sessionID'], TOASTTY_PANEL_ID=agent['panelID']),
                          capture_output=True, text=True, timeout=120)
    require(done.returncode == 0, f'release-complete failed: {done.stdout} {done.stderr}')
    run.status(release_task, 'idle')
    run.cli('coordinator', 'open')
    ui.activate()
    turns = run.tell_in_chat('The release finished. What did it ship?')
    released = card_for(cards_in(run.said(turns)), release_task.id, 'released')
    run.check('the coordinator brings the finished release as a released card',
              len(released) == 1 and valid(released[0], 'released'), run.said(turns)[-2000:])
    release_prefix = f'toastty-card-{released[-1]["id"]}' if released else None
    if release_prefix:
        wait_for('the released card\'s tag', lambda: 'v0.10.1' in run.texts(f'{release_prefix}-tags'), timeout=90)
        run.check('the released card shows the reported tag', 'v0.10.1' in run.texts(f'{release_prefix}-tags'),
                  run.texts(release_prefix)[:600])
        run.check('a release waits for nothing: the count still says one', run.shows_label('1 card waits for you'),
                  run.texts(WAITING))
        run.capture('released-card')
        run.step('the released card shows the release\'s tag', card=run.texts(release_prefix)[:800])

    # 8. A relaunch draws the same lines and the same count.
    skill.coordinator_check.wait_for_layout(run.runtime_home, '"isCoordinator"')
    time.sleep(3)
    run.instance.kill()
    run.start_instance()
    wait_for('the coordinator after the relaunch', lambda: run.coordinator().get('sessionID'), timeout=120)
    run.status(stuck, 'working')
    run.status(failing, 'idle')
    run.cli('coordinator', 'open')
    run.ui.activate()
    run.ui.dismiss_notice()
    wait_for('the closed card after the relaunch', lambda: run.ui.exists(f'{stopped_prefix}-closed'), timeout=120)
    run.check('after a relaunch the stopped card is still closed', 'Resolved' in run.texts(f'{stopped_prefix}-closed'),
              run.texts(stopped_prefix))
    if notes:
        run.check('after a relaunch the note is still a line', run.ui.exists(f'toastty-card-{notes[0]["id"]}-note'),
                  run.texts(f'toastty-card-{notes[0]["id"]}'))
    if release_prefix:
        wait_for('the released card after the relaunch', lambda: run.ui.exists(f'{release_prefix}-tags'), timeout=60)
        run.check('after a relaunch the released card still shows its tag', 'v0.10.1' in run.texts(f'{release_prefix}-tags'),
                  run.texts(release_prefix)[:600])
    run.check('after a relaunch the retried card is still closed', 'Resolved' in run.texts(f'{retry_prefix}-closed'),
              run.texts(retry_prefix)[:600])
    wait_for('the count after the relaunch', lambda: run.ui.exists(WAITING), timeout=30)
    run.check('after a relaunch the count still says one card waits', run.shows_label('1 card waits for you'), run.texts(WAITING))
    run.capture('relaunch')
    run.step('the relaunch drew the same lines and count')

    # 9. The ready task's pull request merges: its card closes, and the
    # count goes away.
    run.update_pr(ready, state='MERGED', mergedAt=skill.now_iso())
    wait_for('the review card to close', lambda: run.ui.exists(f'{review_prefix}-closed'), timeout=90)
    wait_for('the count to go away', lambda: not run.ui.exists(WAITING), timeout=30)
    run.check('with no card waiting, the count goes away', not run.ui.exists(WAITING), run.texts(WAITING))
    run.capture('nothing-waits')
    run.step('the merge closed the review card; nothing waits')


def main(add_arguments=None, finish=None):
    """`add_arguments` adds a check's own options to the parser, and
    `finish` ends what the check started beside the app, such as a phone."""
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    if add_arguments:
        add_arguments(parser)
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
    if finish:
        finish(run)
    passed = review.finish(run, failure)
    skill.steer.set_directory_trust(run.folder, False)
    for check in run.checks:
        say('check', 'PASS' if check['passed'] else ('FAIL' if check['required'] else 'note'), check['check'])
    say('passed' if passed else 'FAILED')
    raise SystemExit(0 if passed else 1)


if __name__ == '__main__':
    main()
