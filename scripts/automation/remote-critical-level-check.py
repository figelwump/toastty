#!/usr/bin/env python3
"""Check a task's critical level (`task production-down`) in a real app.

Run through scripts/remote/validate.sh --require-remote --validation-command
'python3 scripts/automation/remote-critical-level-check.py', on a build with
two evidence-only changes that never merge: `automation.capture_screenshot`
writes to `TOASTTY_EVIDENCE_DIR` outside automation mode, and
`TOASTTY_EVIDENCE_IN_MEMORY_WEBHOOK_SECRETS=1` keeps webhook keys in memory.
On the mini, the login Keychain call that a webhook makes blocks the app,
over SSH and in the GUI session alike. Without the first change each
capture is recorded as missing; without the second the webhook steps time
out. The approval of the two test webhooks clicks the real sheet through
Accessibility, which SSH has, so the screen must be unlocked. When a
webhook step cannot run, the check records why, goes on without the webhook
steps, and fails at the end.

The check starts its own instance of the wrapper's build, with a throwaway
runtime home and user home and a fake Claude Code for the coordinator and
every task (the one from remote-coordinator-wake-check.py). Two webhooks on
127.0.0.1 receive the events: `pager` with `--events needs_you,critical`,
and `plain` with the default events. Through the real CLI it checks that:
- the task's own agent sets the mark without a task ID; `task get` and
  `task list` report `critical` next to a stage that does not change;
- another task's agent may not set it, and a caller outside every agent
  session may not set it;
- setting it types a digest into the coordinator within seconds, whose line
  for the task ends with the critical level;
- only `pager` gets the `task.critical` event; both get `task.needs_you`
  with `task.critical` when the task then asks;
- the clear sends `task.critical` with `task.critical` null to `pager`;
- the coordinator marks another task, and Done clears it;
- a terminal clears a mark that the coordinator set.
Captures of the sidebar, the Tasks view and the coordinator's chat are taken
before the mark, while the task asks, while its recovery runs, and after the
clear. Evidence goes to remote-critical-level-check.json.
"""

import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time

HERE = Path(__file__).parent


def load(name, file):
    spec = importlib.util.spec_from_file_location(name, HERE / file)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


wake_check = load('wake_check', 'remote-coordinator-wake-check.py')
skill_check = load('skill_check', 'remote-coordinator-skill-check.py')
coordinator_check = wake_check.coordinator_check
require, wait_for, Instance = coordinator_check.require, coordinator_check.wait_for, coordinator_check.Instance

SERVICE = 'vishal.example.app'
CRITICAL_LINE = re.compile(r'; critical: productionDown, ' + re.escape(SERVICE) + r' down since \d{4}-\d\d-\d\dT[\d:.]+Z$')


class Run:
    """What `skill_check.approve_webhook_in_the_sheet` reads from a run."""

    def __init__(self, check, instance, cli, window_id):
        self.root, self.instance, self.cli, self.window_id = check.root, instance, cli, window_id
        self.notes = []


def main():
    if '--gui-session' in sys.argv[1:]:
        skill_check.steer.run_in_gui_session('remote-critical-level-check', __file__, [], timeout=3600)
    check = coordinator_check.Check('fake')
    check.prefix = 'remote-critical-level-check'
    fake_bin = check.root / 'bin'
    fake_bin.mkdir()
    agent = fake_bin / 'claude'
    agent.write_text(wake_check.FAKE_AGENT.replace('__PYTHON__', sys.executable))
    agent.chmod(0o755)
    records = fake_bin / 'agent'
    records.mkdir()
    runtime_home, user_home = check.home('main', [str(agent)])
    subprocess.run(['git', 'init', '-q', str(user_home)], check=True)
    evidence_dir = check.root / 'evidence'
    evidence_dir.mkdir()
    environment = check.environment('main', runtime_home, user_home, TOASTTY_EVIDENCE_DIR=str(evidence_dir),
                                    TOASTTY_EVIDENCE_IN_MEMORY_WEBHOOK_SECRETS='1')
    run_cli, cli = check.cli_runner(environment)
    # A new runtime home shows a notice about skills over the top of the
    # window, which would cover the captures: start with it seen.
    instance = Instance(check.binary, environment, environment['TOASTTY_SOCKET_PATH'], runtime_home,
                        check.artifacts / f'{check.prefix}-app.log',
                        arguments=(*wake_check.coordinator_check.base.START_OFFER_ANSWERED,
                                   '-toastty.claudeSkillsProvisionedNoticeDidShow', 'YES'))
    step = check.step
    pager, plain = skill_check.WebhookReceiver(), skill_check.WebhookReceiver()

    def events():
        log = records / 'events.jsonl'
        return [json.loads(line) for line in log.read_text().splitlines()] if log.is_file() else []

    def digests():
        return [dict(wake_check.parse_digest(event['text']), receivedAt=event['at'])
                for event in events() if event['event'] == 'message' and event['text'].startswith('[Toastty] Wake')]

    def at_prompt():
        current = cli('coordinator', 'status')
        return current.get('status') in ('idle', 'ready') and current.get('agentState') == 'running' and current

    def task(task_id):
        return cli('task', 'get', task_id)

    def listed(task_id):
        return next(t for t in cli('task', 'list')['tasks'] if t['taskID'] == task_id)

    def wait_for_stage(task_id, group, attention=None):
        def reached():
            stage = task(task_id)['stage']
            return stage['group'] == group and (attention is None or stage.get('attention') == attention) and stage
        return wait_for(f'task {task_id} to be {group} {attention or ""}', reached)

    def refused(arguments, session, mention):
        completed = run_cli(*arguments, session=session)
        text = completed.stdout + completed.stderr
        require(completed.returncode != 0 and mention in text, f'toastty {" ".join(arguments)} was not refused: {text}')
        return text.strip()

    def capture(name):
        """The window as the app draws it; evidence only."""
        time.sleep(0.8)
        response = instance.request('automation.capture_screenshot', dict(step=name))
        if not response.get('ok'):
            step('capture unavailable', file=f'{name}.png', error=response.get('error'))
            return
        shutil.copyfile(response['result']['path'], check.artifacts / f'{name}.png')
        check.evidence['captures'].append(f'{name}.png')
        step('captured', file=f'{name}.png')

    def dismiss_skills_banner():
        """A new runtime home shows a notice about skills over the top of the
        window, as remote-coordinator-quick-entry-check.py says; its close
        button is at its right end."""
        driver = check.root / 'ax-drive'
        if not driver.exists():
            subprocess.run(['swiftc', '-O', str(HERE / 'ax-drive.swift'), '-o', str(driver)], check=True, capture_output=True)
        pid = str(instance.process.pid)
        for _ in range(3):
            frame = subprocess.run([str(driver), pid, 'frame', 'banner.managed-agent-skills-provisioned'],
                                   capture_output=True, text=True, timeout=30)
            if frame.returncode != 0:
                return
            x, y, width, height = map(float, frame.stdout.split())
            subprocess.run([str(driver), pid, 'activate'], capture_output=True, timeout=30)
            subprocess.run([str(driver), pid, 'click-at', str(x + width - 24), str(y + height / 2)],
                           capture_output=True, timeout=30)
            time.sleep(0.5)
        step('skills banner still shows')

    def capture_surfaces(moment):
        """The sidebar with the project selected, the Tasks view, and the coordinator's chat."""
        dismiss_skills_banner()
        # Hiding a Tasks view that does not show is refused; that is fine.
        run_cli('action', 'run', 'window.tasks.hide', '--window', window_id)
        cli('action', 'run', 'workspace.select', '--workspace', project_id)
        capture(f'{moment}-sidebar')
        cli('action', 'run', 'window.tasks.show', '--window', window_id)
        capture(f'{moment}-tasks-view')
        run_cli('action', 'run', 'window.tasks.hide', '--window', window_id)
        cli('coordinator', 'open')
        capture(f'{moment}-coordinator')

    def received(receiver, kind, task_id):
        return [event for event in receiver.events(kind) if (event.get('task') or {}).get('id', '').upper() == task_id.upper()]

    try:
        workspaces = instance.wait_until_ready()
        project_id, window_id = workspaces[0]['workspaceID'], workspaces[0]['windowID']
        step('booted', projectWorkspace=project_id)
        opened = cli('coordinator', 'open')
        require(opened['agentState'] == 'running', f'Open did not start the coordinator: {opened}')
        wait_for('the coordinator at its prompt', at_prompt)
        coordinator_session = cli('coordinator', 'status')['sessionID']

        # Two webhooks, approved in the sheet as the user does.
        run = Run(check, instance, cli, window_id)
        webhooks_blocked = None
        try:
            added = cli('webhook', 'add', 'pager', pager.url, '--auth', 'none', '--events', 'needs_you,critical')
            require(added['events'] == ['needs_you', 'critical'], f'The pager webhook should name both events: {added}')
            sheet = skill_check.approve_webhook_in_the_sheet(run, 'pager')
            require('Critical' in sheet, f'The approval sheet should list the critical event: {sheet!r}')
            step('pager approved', events=added['events'], sheet=sheet)
            cli('webhook', 'add', 'plain', plain.url, '--auth', 'none')
            skill_check.approve_webhook_in_the_sheet(run, 'plain')
            step('plain approved')
        except AssertionError as error:
            webhooks_blocked = str(error)
            step('webhook steps skipped', reason=webhooks_blocked, notes=run.notes)

        def create(title):
            created = cli('task', 'create', title, '--workspace', project_id, '--wait', '--timeout', '90')
            require(created['setup']['state'] == 'started', f'The task did not start: {created}')
            wait_for_stage(created['taskID'], 'needsYou', 'agentFinished')
            return created['taskID'], created['setup']['sessionID']

        outage_id, outage_session = create('Update the Computer')
        other_id, other_session = create('Fix the unread dot')
        cli('action', 'run', 'workspace.select', '--workspace', project_id)
        wait_for('the coordinator at its prompt', at_prompt, timeout=60)
        capture_surfaces('1-before')
        stage_before = task(outage_id)['stage']
        require(task(outage_id)['critical'] is None, 'A new task is not critical')

        # The task's own agent marks its task; others may not.
        refusal = refused(('task', 'production-down', outage_id, '--service', SERVICE), other_session,
                          "Only the task's own agent or the coordinator")
        terminal_refusal = refused(('task', 'production-down', outage_id, '--service', SERVICE), None,
                                   "Only the task's own agent or the coordinator can mark")
        seen = len(digests())
        set_at = time.time()
        marked = cli('task', 'production-down', '--service', SERVICE, session=outage_session)
        require(marked['taskID'] == outage_id and marked['critical']['service'] == SERVICE
                and marked['critical']['reason'] == 'productionDown' and marked['productionDown']['setBy'] == 'taskAgent',
                f'The mark is not on the task: {marked}')
        got = task(outage_id)
        require(got['critical'] == marked['critical'], f'task get should report the level: {got["critical"]}')
        require(got['stage']['group'] == stage_before['group'], f'The stage should not change: {got["stage"]}')
        require(listed(outage_id)['critical'] == marked['critical'], 'task list should report the level')
        require(listed(other_id)['critical'] is None, 'Another task is not critical')
        step('marked by its own agent', critical=marked['critical'], stage=got['stage'],
             refusedForOtherAgent=refusal, refusedForTerminal=terminal_refusal)

        # The coordinator hears of it at once.
        def critical_digest():
            for candidate in digests()[seen:]:
                for line in candidate['text'].split('\n'):
                    if outage_id.upper() in line.upper() and CRITICAL_LINE.search(line):
                        return candidate, line
            return None

        digest, line = wait_for('the critical digest', critical_digest, timeout=30)
        require(digest['text'].split('\n')[1] == line, f'The critical task should come first: {digest["text"]!r}')
        step('coordinator woken', seconds=round(digest['receivedAt'] - set_at, 2), line=line)

        # Only the webhook that opted in gets the critical event.
        if webhooks_blocked is None:
            on = wait_for('the critical event', lambda: received(pager, 'task.critical', outage_id), timeout=30)
            require(on[0]['task']['critical']['service'] == SERVICE, f'The event should carry the level: {on[0]}')
            time.sleep(2)
            require(not received(plain, 'task.critical', outage_id), 'The plain webhook should not get critical events')
            step('critical event delivered', pagerEvent=on[0])

        # The task asks: both webhooks get needs_you with the level.
        cli('task', 'needs-reply', '--question', 'Roll back to 0.10.2?', session=outage_session)
        wait_for_stage(outage_id, 'needsYou', 'awaitingReply')
        for receiver, name in ((pager, 'pager'), (plain, 'plain')) if webhooks_blocked is None else ():
            asks = wait_for(f'{name} needs_you', lambda r=receiver: [e for e in received(r, 'task.needs_you', outage_id)
                                                                    if (e['task'].get('critical') or {}).get('service') == SERVICE],
                            timeout=30)
            step(f'{name} got needs_you with the level', event=asks[-1])
        capture_surfaces('2-asks')

        # The recovery runs: the stage is Running, and the level stays.
        (records / f'hold-{outage_session}').write_text('')
        cli('task', 'send', outage_id, 'Approved once: run the rollback.')
        wait_for_stage(outage_id, 'running')
        require(task(outage_id)['critical']['service'] == SERVICE, 'The level should stay while the recovery runs')
        capture_surfaces('3-recovery-running')
        (records / f'hold-{outage_session}').unlink()

        # The agent clears it: one more critical event, with no level.
        cleared = cli('task', 'production-down', '--clear', session=outage_session)
        require(cleared['critical'] is None and cleared['productionDown'] is None, f'The mark should be gone: {cleared}')
        if webhooks_blocked is None:
            off = wait_for('the clearing event', lambda: [e for e in received(pager, 'task.critical', outage_id)
                                                         if e['task'].get('critical') is None], timeout=30)
            step('cleared by its own agent', pagerEvent=off[-1])
        capture_surfaces('4-cleared')

        # The coordinator marks another task; Done clears it.
        by_coordinator = cli('task', 'production-down', other_id, '--service', 'db.example.app', session=coordinator_session)
        require(by_coordinator['productionDown']['setBy'] == 'coordinator', f'The coordinator set it: {by_coordinator}')
        # Toastty samples the tasks about once a second: let it see the level.
        if webhooks_blocked is None:
            wait_for('the other task critical event', lambda: [e for e in received(pager, 'task.critical', other_id)
                                                               if e['task'].get('critical')], timeout=30)
        else:
            time.sleep(3)
        cli('task', 'mark-done', other_id)
        done = task(other_id)
        require(done['critical'] is None and done['productionDown'] is None, f'Done should clear the mark: {done}')
        if webhooks_blocked is None:
            wait_for('the other task clearing event', lambda: [e for e in received(pager, 'task.critical', other_id)
                                                              if e['task'].get('critical') is None], timeout=30)
        step('coordinator mark cleared by Done')

        # A terminal clears a mark that the coordinator set.
        cli('task', 'production-down', outage_id, '--service', SERVICE, session=coordinator_session)
        user_cleared = cli('task', 'production-down', outage_id, '--clear')
        require(user_cleared['critical'] is None, f'A terminal should clear the mark: {user_cleared}')
        step('cleared from a terminal')

        check.evidence['pager'] = [json.loads(r['body']) for r in pager.received]
        check.evidence['plain'] = [json.loads(r['body']) for r in plain.received]
        check.evidence['digests'] = [d['text'] for d in digests()]
        require(webhooks_blocked is None, f'Every step passed except the webhooks: {webhooks_blocked}')
        check.evidence['status'] = 'passed'
    finally:
        for receiver in (pager, plain):
            receiver.close()
        try:
            instance.kill()
        except Exception:
            pass
        check.copy_instance_log(runtime_home, 'main')
        check.finish()
    print('[critical-level-check] passed', flush=True)


if __name__ == '__main__':
    main()
