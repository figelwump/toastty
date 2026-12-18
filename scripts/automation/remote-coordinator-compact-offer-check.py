#!/usr/bin/env python3
"""Live check: Claude Code's "We recommend compacting earlier" offer in the
coordinator's terminal, answered with the keyboard after Show Terminal.

Claude Code shows the offer in its terminal only, and the chat cannot answer
it. Real Claude Code no longer shows it to the validation account: it is a
server experiment that the server turned off, and since Claude Code 2.1.334
the default window of 1M models is not above the offer's default. No setting
of a check brings it back. So the coordinator here is
`claude-compact-offer-standin.py`: it reports Claude Code's hooks, writes its
transcript, and draws the offer with the words, the layout and the keys of
Claude Code 2.1.330, after the turn that asks for COMPACT-TRIGGER. Then the
check checks what a person meets:

1. A message sent in the chat waits, and the chat says that the coordinator
   waits for an answer in the terminal.
2. Show Terminal, in the full view's chat or in the dock (`--host dock`),
   gives the terminal the keyboard: one second later an arrow key moves the
   offer's choice. Arrow keys go as a keyboard sends them.
3. The wheel moves the terminal's view up and the offer out of it. The
   message still waits: typed now, it would go into the offer.
4. Escape closes the offer, and the coordinator gets the waiting message
   once. No text reached the offer while it showed.

It sends nothing to Claude and uses no subscription usage.

Run on the Mac mini:
  sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \\
    --validation-command 'python3 scripts/automation/remote-coordinator-compact-offer-check.py --gui-session'

`--record-bytes` puts `pty-recorder.py` between the terminal and the
stand-in, and keeps every byte that it receives, with its time, beside the
evidence.
"""
import importlib.util
import json
from pathlib import Path
import shlex
import sys
import time

HERE = Path(__file__).resolve().parent
NAME = 'remote-coordinator-compact-offer-check'
TITLE = 'We recommend compacting earlier'
SCROLLED = 'Jump to bottom'
TRIGGER = 'COMPACT-TRIGGER'
MARKER = 'COMPACT-QUEUE-DELIVERED'
STANDIN = HERE / 'claude-compact-offer-standin.py'


def load(name, file):
    spec = importlib.util.spec_from_file_location(name, HERE / file)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


first = load('coordinator_first_run_check', 'remote-coordinator-first-run-check.py')
require, wait_for = first.require, first.wait_for


class Run(first.Run):
    def __init__(self, check, claude, record_bytes):
        super().__init__(check, 'offer', claude, asks_start_offer=False)
        # The log then has each forwarded key, beside the record of key
        # presses that Toastty keeps after Show Terminal.
        self.environment['TOASTTY_LOG_LEVEL'] = 'debug'
        self.bytes_log = check.artifacts / f'{NAME}-bytes-to-claude.jsonl'
        self.bytes_log.unlink(missing_ok=True)
        # Toastty takes a profile whose command is named `claude`.
        command = [sys.executable, str(STANDIN), '--transcript-dir', str(self.project), '--offer-after', TRIGGER,
                   '--real-claude', claude]
        if record_bytes:
            command = [sys.executable, str(HERE / 'pty-recorder.py'), str(self.bytes_log), *command]
        shim = self.user_home / 'standin-bin/claude'
        shim.parent.mkdir()
        shim.write_text(f'#!/bin/sh\nexec {shlex.join(command)} "$@"\n')
        shim.chmod(0o755)
        (self.user_home / '.toastty/agents.toml').write_text(
            f'[claude]\ndisplayName = "Claude Code"\nargv = {json.dumps([str(shim)])}\n')
        (self.user_home / '.toastty/tasks.toml').write_text('[coordinator]\nagent = "claude"\n')

    def offer(self, screen=None):
        """The offer's two choices as the terminal shows them, or ''."""
        screen = self.screen() if screen is None else screen
        return ' | '.join(line.strip() for line in screen.splitlines()
                          if 'Autocompact at' in line or 'Keep auto' in line)

    def received_since(self, moment):
        if not self.bytes_log.is_file():
            return None
        records = [json.loads(line) for line in self.bytes_log.read_text().splitlines() if line.strip()]
        return [record['bytes'] for record in records if record['at'] >= moment]

    def standin_events(self, event=None):
        """What the stand-in recorded: messages, the offer's keys, stray input."""
        path = self.project / 'standin-events.ndjson'
        records = [json.loads(line) for line in path.read_text().splitlines() if line.strip()] if path.is_file() else []
        return [record for record in records if event is None or record['event'] == event]

    def press(self, key, settle=0.7):
        """One key press: whether the offer changed, and what Claude received."""
        before, moment = self.offer(), time.time()
        self.ui.run('key', key)
        time.sleep(settle)
        after, status = self.offer(), self.status()
        self.check.step('Key at the offer', key=key, before=before, after=after, changed=after != before,
                        hold=status.get('hold'), queued=status.get('queuedCount'),
                        claudeReceived=self.received_since(moment))
        return after != before

    def terminal_point(self):
        """A point in the full view's terminal, right of the sidebar."""
        x, y, width, height = map(int, self.ui.run('window-frame')[1].split())
        return str(int(x + width * 0.62)), str(int(y + height * 0.5))

    def finish(self):
        log = self.project / 'standin-events.ndjson'
        if log.is_file():
            (self.check.artifacts / f'{NAME}-standin-events.ndjson').write_bytes(log.read_bytes())
        super().finish()

    def deliveries(self):
        """How often the coordinator received the waiting message: as a turn's
        prompt or, during a turn, as a steer."""
        return sum(1 for event in self.standin_events('message') if MARKER in event['text'])


def run(check, claude, host, record_bytes):
    current = Run(check, claude, record_bytes)
    try:
        current.launch()
        current.cli('coordinator', 'open')
        current.ui.run('activate')
        wait_for('Claude at its prompt', current.at_prompt, timeout=85)
        current.ui.send('Reply with exactly: COMPACT-SEED')
        current.wait_for_reply('COMPACT-SEED', timeout=90)
        wait_for('Claude done with the first turn', current.at_prompt, timeout=20)
        wait_for('the chat composer', lambda: current.ui.exists('coordinator.chat.composer'), timeout=30)
        current.ui.send(f'Ignore the previous synthetic numbers. Reply with just: {TRIGGER}')
        current.wait_for_reply(TRIGGER, timeout=90)
        wait_for("Claude Code's compact offer", lambda: TITLE in current.screen(), timeout=35)
        check.step('The offer shows', offer=current.offer())

        # 1. A message waits, and the chat says why.
        if host == 'dock':
            current.ui.run('click', 'coordinator.panel.dock')
            wait_for('the dock', lambda: current.ui.exists('coordinator.dock')
                     and not current.ui.exists('coordinator.panel.mode-toggle'), timeout=20)
        current.ui.send(f'Reply with exactly: {MARKER}')
        wait_for('the waiting message', lambda: current.status()['queuedCount'] == 1, timeout=15)
        wait_for('the notice with Show Terminal',
                 lambda: current.ui.exists('coordinator.chat.notice.show-terminal'), timeout=20)
        hold = current.status().get('hold')
        check.step('The chat says why its message waits', hold=hold,
                   notice=current.ui.texts('coordinator.chat.notice'))
        require(hold == 'terminalDialog', f'The message waits for {hold}, not for the dialog')
        current.capture('chat-holds-message')

        # 2. Show Terminal gives the terminal the keyboard.
        current.ui.run('click', 'coordinator.chat.notice.show-terminal')
        time.sleep(1)
        moved = [current.press(key) for key in ('down', 'up', 'right', 'left')]
        current.capture('after-arrows')
        require(all(moved), f'One second after Show Terminal, the arrow keys did not move the offer: {moved}')
        require(current.status().get('hold') == 'terminalDialog',
                f"Arrow keys changed why the message waits: {current.status().get('hold')}")
        wait_for('the terminal in place of the chat', lambda: not current.ui.exists('coordinator.chat'), timeout=20)

        # 3. The wheel moves the offer out of the page. The message still waits.
        point = current.terminal_point()
        current.ui.run('scroll-at', *point, '4')
        # Claude Code moves its own page and shows "Jump to bottom", or the
        # terminal moves its view up: either way the choices leave the screen.
        # A failed read of the terminal is empty text, not a scroll.
        wait_for("the offer's choices away from the screen",
                 lambda: (screen := current.screen()).strip()
                 and (SCROLLED in screen or not current.offer(screen)), timeout=10)
        time.sleep(2)
        status = current.status()
        check.step('The wheel moved the page up', offerOnPage=TITLE in current.screen(), hold=status.get('hold'),
                   queued=status.get('queuedCount'), deliveries=current.deliveries())
        current.capture('page-scrolled-up')
        require(status.get('queuedCount') == 1 and current.deliveries() == 0,
                'Toastty typed the waiting message while the offer was out of the page')
        require(status.get('hold') == 'terminalDialog', f"The message waits for {status.get('hold')}")
        current.ui.run('scroll-at', *point, '-8')
        wait_for('the offer on the page again', lambda: SCROLLED not in (screen := current.screen())
                 and current.offer(screen), timeout=10)
        require(current.press('down'), 'After the wheel, the arrow key did not move the offer')

        # 4. Escape closes the offer, and Claude gets the message once.
        moment = time.time()
        current.ui.run('key', 'escape')
        wait_for('Escape to close the offer', lambda: TITLE not in current.screen(), timeout=8)
        check.step('Escape closed the offer', claudeReceived=current.received_since(moment))
        current.ui.run('click', 'coordinator.panel.mode-toggle')
        wait_for('the chat again', lambda: current.ui.exists('coordinator.chat'), timeout=15)
        current.wait_for_reply(MARKER, timeout=90)
        require(current.deliveries() == 1, f'Claude got the waiting message {current.deliveries()} times')
        require(current.status()['queuedCount'] == 0, 'A message still waits')
        stray = current.standin_events('stray')
        check.step('What reached the offer', keys=[(e['key'], e['changed']) for e in current.standin_events('offer key')],
                   closed=current.standin_events('offer closed'), stray=stray)
        require(not stray, f'Text reached the offer while it showed: {stray}')
        require([e.get('answer') for e in current.standin_events('offer closed')] == ['esc'],
                f"The offer did not close once with Escape: {current.standin_events('offer closed')}")
        check.step('Claude got the waiting message once', notice=current.ui.texts('coordinator.chat.notice'))
        current.capture('message-delivered')
    except Exception:
        if current.ui:
            try:
                check.step('failure', terminal=current.screen()[-2000:], status=current.status())
                current.capture('failure')
            except Exception:  # noqa: BLE001 - the first failure matters
                pass
        raise
    finally:
        current.finish()


def main():
    arguments = sys.argv[1:]
    host = 'dock' if '--host' in arguments and arguments[arguments.index('--host') + 1] == 'dock' else 'panel'
    if '--gui-session' in arguments:
        first.chat.run_in_gui_session([argument for argument in arguments if argument != '--gui-session'],
                                      name=NAME, script=__file__)
    claude = str(Path.home() / '.local/bin/claude')
    check = first.Check()
    check.prefix = NAME
    try:
        check.step('Target', coordinator='claude-compact-offer-standin.py (Claude Code 2.1.330 offer)',
                   app=str(check.bundle), host=host)
        run(check, claude, host, '--record-bytes' in arguments)
        check.evidence['status'] = 'passed'
    except Exception as error:
        check.evidence['failure'] = repr(error)
        raise
    finally:
        first.remove_projects(check.own_folders)
        check.finish()
    print(f'[{NAME}] passed', flush=True)


if __name__ == '__main__':
    main()
