#!/usr/bin/env python3
"""Send a child's progress note through the real app, CLI and provider hooks.

Run through scripts/remote/validate.sh --scope working-tree
--validation-command 'python3 scripts/automation/remote-child-task-message-check.py'.
The app and agent fixtures use disposable homes and no provider account.
"""

import argparse
import importlib.util
import json
import shutil
import subprocess
import sys
import time
from pathlib import Path

# The existing wake check supplies the fake provider and the isolated app setup.
spec = importlib.util.spec_from_file_location(
    'coordinator_wake', Path(__file__).with_name('remote-coordinator-wake-check.py'))
wake = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wake)


def run(check, expect_baseline):
    require, wait_for = wake.require, wake.wait_for
    fake_bin = check.root / 'bin'
    fake_bin.mkdir()
    agent = fake_bin / 'claude'
    agent.write_text(wake.FAKE_AGENT.replace('__PYTHON__', sys.executable).replace("    hook('Stop')", """\
    if message.endswith('Progress: simulate an error.'):
        status('error', 'Fixture agent stopped with an error')
    else:
        hook('Stop')"""))
    agent.chmod(0o755)
    events_path = fake_bin / 'agent' / 'events.jsonl'
    runtime_home, user_home = check.home('main', [str(agent)])
    subprocess.run(['git', 'init', '-q', str(user_home)], check=True)
    environment = check.environment('main', runtime_home, user_home)
    run_cli, cli = check.cli_runner(environment)
    instance = wake.Instance(check.binary, environment, environment['TOASTTY_SOCKET_PATH'],
                             runtime_home, check.artifacts / f'{check.prefix}-app.log')

    def events():
        return [json.loads(line) for line in events_path.read_text().splitlines()] if events_path.exists() else []

    def task(task_id):
        return cli('task', 'get', task_id)

    def create(title, sender=None):
        created = cli('task', 'create', title, '--workspace', project, '--wait', '--timeout', '90', session=sender)
        task_id, session_id = created['taskID'], created['setup']['sessionID']
        wait_for(f'{title} to finish its first turn', lambda: task(task_id)['agentState']['state'] in ('ready', 'idle'))
        return task_id, session_id

    def send_note(parent, parent_session, child_session, message, after_send=None, during_turn=None,
                  state=('ready', 'idle')):
        def turns_ended():
            return sum(event['event'] == 'turn ended' and event['session'] == parent_session for event in events())

        before = turns_ended()
        sent = cli('task', 'send', parent, message, session=child_session)
        if after_send is not None:
            after_send(sent)
        heard = wait_for('the parent to read the child note', lambda: next((
            event for event in events() if event['event'] == 'message' and event['session'] == parent_session
            and event['text'].endswith(message)), None))
        require(heard['text'].startswith('[Toastty] From task '), f'The note lost its sender: {heard}')
        if during_turn is not None:
            during_turn()
        wait_for('the parent to end the note turn', lambda: turns_ended() == before + 1
                 and task(parent)['agentState']['state'] in state)
        return sent

    def digests_for(task_id):
        return [event['text'] for event in events()
                if event['event'] == 'message' and event['session'] == coordinator_session
                and event['text'].startswith(wake.HEADER) and task_id in wake.parse_digest(event['text'])['tasks']]

    try:
        project = instance.wait_until_ready()[0]['workspaceID']
        wait_for('the top-level workspace to resolve its project',
                 lambda: any(w['workspaceID'] == project
                             and user_home in [Path(cwd).resolve() for cwd in w['terminalCwds']]
                             for w in instance.query('workspace.list')['workspaces']))
        parent, parent_session = create('Parent waiting for child')
        child, child_session = create('Child reporting progress', sender=parent_session)
        require(task(child)['parentTaskID'] == parent, 'The reporting task must be the actual child')
        space = task(parent)['setup']['taskSpaceWorkspaceID']
        panel = task(parent)['agentState']['panelID']
        cli('action', 'run', 'workspace.focus-panel', '--workspace', space, '--panel', panel)
        wait_for('the parent to be idle after reading its first turn', lambda: task(parent)['stage']['group'] == 'idle')
        cli('action', 'run', 'workspace.select', '--workspace', project)
        cli('coordinator', 'open')
        coordinator_session = wait_for('the coordinator at its prompt', lambda: (
            status['sessionID'] if (status := cli('coordinator', 'status')).get('status') in ('idle', 'ready')
            and status.get('agentState') == 'running' else None))
        time.sleep(wake.SETTLE + 2)

        before = len(digests_for(parent))
        sent = send_note(parent, parent_session, child_session, 'Progress: the fixture ran.')
        time.sleep(wake.SETTLE + 5)
        progress_task = task(parent)
        progress_digests = digests_for(parent)[before:]
        require(progress_task['stage'].get('attention') == 'agentFinished',
                f"The parent lost its unread finish: {progress_task['stage']}")
        check.step('child note alone', delivery=sent['delivery'], stage=progress_task['stage'], digests=progress_digests)

        before = len(digests_for(parent))
        asked = cli('task', 'needs-reply', '--question', 'Which check should run next?', session=parent_session)
        question = asked['replyRequest']
        require(question.get('id'), f'The task did not get an answerable question: {asked}')
        wait_for('the question to wake the coordinator', lambda: any(
            'needsYou (awaitingReply)' in digest for digest in digests_for(parent)[before:]))
        before = len(digests_for(parent))
        hold = events_path.parent / f'hold-{parent_session}'

        def let_running_settle():
            def running_in_outbox():
                outbox = wake.read_outbox(runtime_home)
                return outbox and any(change['taskID'] == parent and change['group'] == 'running'
                                      for change in outbox.get('coordinator', {}).get('changes', []))

            wait_for('the running stage to settle during the child note', running_in_outbox)
            hold.unlink()

        if not expect_baseline:
            hold.touch()
        sent = send_note(parent, parent_session, child_session, 'Progress: one more fixture ran.',
                         during_turn=None if expect_baseline else let_running_settle)
        after = task(parent)
        check.step('child note during question', delivery=sent['delivery'], before=question, after=after['replyRequest'],
                   stage=after['stage'], questionAnswers=after['questionAnswers'])
        if expect_baseline:
            require(any('needsYou (agentFinished)' in digest for digest in progress_digests),
                    'Expected a coordinator wake for the standalone child note')
            require(after['replyRequest'] is None, 'Expected the child note to close the question on the old build')
            return
        require(not progress_digests, 'A child note alone woke the coordinator')
        require(after['replyRequest'] == question and after['stage'].get('attention') == 'awaitingReply',
                "The child's turn closed the parent's question")
        time.sleep(wake.SETTLE + 5)
        require(len(digests_for(parent)) == before, 'The same question woke the coordinator again')

        replacement = cli('task', 'needs-reply', '--question', 'Which check should run next?', session=parent_session)
        replacement_question = replacement['replyRequest']
        require(replacement_question['id'] != question['id'], 'The replacement reused the original question')
        wait_for('the replacement question to wake the coordinator', lambda: any(
            'needsYou (awaitingReply)' in digest for digest in digests_for(parent)[before:]))
        check.step('the same question stayed quiet and a replacement woke the coordinator')

        before = len(digests_for(parent))
        cli('session', 'status', '--session', parent_session, '--kind', 'needs_approval', '--summary', 'Fixture permission prompt')
        permission = wait_for('the permission stop to wake the coordinator', lambda: next((
            digest for digest in digests_for(parent)[before:] if 'needsYou (agentNeedsInput)' in digest), None))

        def return_to_prompt(sent):
            require(sent['delivery'] == 'queued', f'The child message did not wait for permission: {sent}')
            cli('session', 'status', '--session', parent_session, '--kind', 'ready', '--summary', 'Fixture open prompt')

        sent = send_note(parent, parent_session, child_session, 'Progress: report saved during permission.',
                         after_send=return_to_prompt)
        after = task(parent)
        require(after['replyRequest'] == replacement_question, 'The saved child note cleared the question')
        require(any(message['messageID'] == sent['messageID'] and message['state'] in ('sent', 'sentUnconfirmed')
                    for message in after['queuedMessages']), 'The saved delivery was not recorded')
        check.step('a permission stop woke the coordinator and the saved child note preserved the question',
                   digest=permission, delivery=sent['delivery'])

        denied = run_cli('task', 'needs-reply', parent, '--clear', session=child_session)
        require(denied.returncode != 0 and task(parent)['replyRequest'] == replacement_question,
                "The child was able to withdraw the parent's question")
        withdrawn = cli('task', 'needs-reply', '--clear', session=parent_session)
        require(withdrawn['replyRequest'] is None, 'The parent could not withdraw its own question')
        check.step('only the parent could withdraw its question')

        before = len(digests_for(parent))
        cli('task', 'ready-for-review', session=parent_session)
        checkpoint = wait_for('the checkpoint to wake the coordinator', lambda: next((
            digest for digest in digests_for(parent)[before:] if 'needsYou (readyForReview)' in digest), None))
        check.step('checkpoint woke the coordinator', digest=checkpoint)

        before = len(digests_for(parent))
        send_note(parent, parent_session, child_session, 'Progress: simulate an error.', state=('error',))
        error = wait_for('the error to wake the coordinator', lambda: next((
            digest for digest in digests_for(parent)[before:] if 'needsYou (agentError)' in digest), None))
        check.step('a child-note turn that stopped with an error woke the coordinator', digest=error)
    finally:
        instance.kill()
        check.copy_instance_log(runtime_home, 'main')
        if events_path.exists():
            shutil.copyfile(events_path, check.artifacts / f'{check.prefix}-agent-events.jsonl')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--expect-baseline', action='store_true', help='Reproduce both failures on the original build')
    options = parser.parse_args()
    check = wake.WakeCheck('fake')
    check.prefix = 'remote-child-task-message-check'
    try:
        run(check, options.expect_baseline)
        check.evidence['status'] = 'passed'
    except Exception as error:
        check.evidence['failure'] = repr(error)
        raise
    finally:
        check.finish()


if __name__ == '__main__':
    main()
