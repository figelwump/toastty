#!/usr/bin/env python3
"""A stand-in for Claude Code that shows Claude Code 2.1.330's
"We recommend compacting earlier" offer, for the compact-offer check.

Real Claude Code no longer shows that offer to the validation account. The
offer is a server experiment (`tengu_binary_music`) that the server turned
off, and since 2.1.334 the default `auto` window of 1M models (400K) is not
above the offer's default, so Claude Code skips it with
`window_not_above_default`. A window from a launch flag, an environment
variable or a settings file other than the user's own also blocks it. No
setting of a check can bring it back.

This script does what Toastty meets of Claude Code at that offer:

- It reports Claude Code's hooks (SessionStart, UserPromptSubmit, Stop)
  through `toastty session ingest-agent-event`, and writes Claude Code's
  transcript records, so that the chat shows the conversation.
- Each message typed at its prompt is a turn. The reply to
  "Reply with exactly: X" or "Reply with just: X" is X.
- After the turn whose message holds `--offer-after`, it draws the offer in
  place of the prompt, with the words and the layout of Claude Code 2.1.330:
  Up and Down move the choice, Left and Right change the size, Escape closes
  the offer ("not now"), and Return confirms the choice. The offer stays in
  the terminal's page, so the wheel scrolls it out of the view as it did in
  2.1.330.
- Text that reaches it while the offer shows does not go into the
  conversation: it records it as `stray` in its log, so the check can
  tell that Toastty typed into the dialog. The log is `standin-events.ndjson`
  beside the transcript: not `.jsonl`, which a reader of transcripts takes.

It changes nothing in the Claude account. `--version`, `plugin`, `mcp` and
`config` go to the real Claude CLI named by `--real-claude`.

Options, before Toastty's own: `--transcript-dir <dir>` (required): where
the transcript and the log go; `--offer-after <text>`; `--real-claude <path>`.
"""
import json
import os
import queue
import select
import shutil
import signal
import subprocess
import sys
import termios
import textwrap
import threading
import time
import tty
import uuid

TITLE = 'We recommend compacting earlier'
CONTROLS = '\u2191/\u2193 choose \xb7 \u2190/\u2192 change size \xb7 enter confirm \xb7 esc not now'
# Claude Code 2.1.330's sizes below a 1M window, and its default.
SIZES = [300_000, 400_000, 500_000, 600_000, 700_000, 800_000, 900_000]
DEFAULT_SIZE = 400_000
WINDOW = '1m'
CONTEXT_TOKENS = 232_579


def own_options(arguments):
    """Takes this script's options off the front of the arguments."""
    options = {}
    while arguments[:1] and arguments[0] in ('--transcript-dir', '--offer-after', '--real-claude'):
        options[arguments[0][2:]] = arguments[1]
        arguments = arguments[2:]
    return options, arguments


options, arguments = own_options(sys.argv[1:])
if arguments[:1] and arguments[0] in ('--version', '-v', 'plugin', 'mcp', 'config'):
    real = next((path for path in (options.get('real-claude'), shutil.which('claude')) if path and os.path.isfile(path)), None)
    if real:
        os.execv(real, [real, *arguments])
    print('2.1.330 (Claude Code)')
    sys.exit(0)

here = options['transcript-dir']
os.makedirs(here, exist_ok=True)
offer_after = options.get('offer-after')
session, panel, cli = (os.environ[name] for name in ('TOASTTY_SESSION_ID', 'TOASTTY_PANEL_ID', 'TOASTTY_CLI_PATH'))
resumed = '--resume' in arguments
native = arguments[arguments.index('--resume') + 1] if resumed else str(uuid.uuid4())
transcript = os.path.join(here, native + '.jsonl')
last_uuid = [None]
if resumed and os.path.exists(transcript):
    with open(transcript) as handle:
        rows = [json.loads(line) for line in handle if line.strip()]
    last_uuid[0] = next((row.get('uuid') for row in reversed(rows) if row.get('uuid')), None)


# MARK: - Transcript, hooks, log


def now():
    return time.strftime('%Y-%m-%dT%H:%M:%S', time.gmtime()) + '.%03dZ' % int((time.time() % 1) * 1000)


def write(record):
    record_id = str(uuid.uuid4())
    record.update(sessionId=native, uuid=record_id, parentUuid=last_uuid[0], isSidechain=False, timestamp=now(),
                  cwd=os.getcwd())
    last_uuid[0] = record_id
    with open(transcript, 'a') as handle:
        handle.write(json.dumps(record) + '\n')


def user_record(text):
    write(dict(type='user', promptId=str(uuid.uuid4()), message=dict(role='user', content=text)))


def assistant_record(text):
    write(dict(type='assistant', message=dict(role='assistant', model='claude-fable-5-2', stop_reason='end_turn',
                                              content=[dict(type='text', text=text)])))


def steer_record(text):
    write(dict(type='attachment', attachment=dict(type='queued_command', prompt=text, commandMode='prompt',
                                                  origin=dict(kind='human'), source_uuid=str(uuid.uuid4()))))


def log(event, **facts):
    with open(os.path.join(here, 'standin-events.ndjson'), 'a') as handle:
        handle.write(json.dumps(dict(event=event, at=time.time(), **facts)) + '\n')


def hook(event, **fields):
    subprocess.run(
        [cli, 'session', 'ingest-agent-event', '--source', 'claude-hooks', '--session', session, '--panel', panel],
        input=json.dumps(dict(hook_event_name=event, session_id=native, transcript_path=transcript, cwd=os.getcwd(),
                              **fields)),
        text=True, capture_output=True)


def reply_to(text):
    for lead in ('Reply with exactly:', 'Reply with just:'):
        if lead in text:
            words = text.split(lead, 1)[1].split()
            if words:
                return words[0]
    return 'Done.'


# MARK: - The page


def size_text(tokens):
    return f'{tokens // 1000}k'


class Page:
    """Claude's page: lines already written, then a live part at the
    bottom (the prompt or the offer) that is drawn again in place. Each
    change of the page is one write, so a reader of the screen never sees
    the live part half drawn."""

    def __init__(self):
        self.live_rows = 0
        self.render = None

    def columns(self):
        return max(40, shutil.get_terminal_size((120, 40)).columns)

    def put(self, text):
        sys.stdout.write(text)
        sys.stdout.flush()

    def erase_live(self):
        """The bytes that move to the live part's first row and erase it."""
        up = f'\033[{self.live_rows - 1}A' if self.live_rows > 1 else ''
        self.live_rows = 0
        return f'\r{up}\033[J'

    def live_text(self, render):
        columns = self.columns()
        lines = [line[:columns - 1] for line in render()]
        self.render, self.live_rows = render, len(lines)
        return '\r\n'.join(lines)

    def draw_live(self, render):
        """Draws the live part from `render()`, over the one before."""
        self.put(self.erase_live() + self.live_text(render))

    def drop_live(self):
        """Takes the live part off the page."""
        self.put(self.erase_live())
        self.render = None

    def redraw_after_resize(self):
        if self.render is None:
            return
        # The terminal may have wrapped the live part again: count its rows
        # at the new width before moving up over it.
        columns = self.columns()
        self.live_rows = sum(max(1, -(-len(line[:columns - 1]) // columns)) for line in self.render())
        self.draw_live(self.render)

    def write_above(self, lines):
        """Writes lines into the conversation, above the live part."""
        render = self.render
        text = self.erase_live() + ''.join(line + '\r\n' for line in lines)
        self.render = None
        self.put(text + (self.live_text(render) if render else ''))


page = Page()


def prompt_lines():
    rule = '\u2500' * (page.columns() - 1)
    return [rule, '\u276f ', rule, '  \u23f5\u23f5 auto mode on (shift+tab to cycle)']


class Offer:
    def __init__(self):
        self.choice = 'accept'  # The account's order was lower_first.
        self.size = SIZES.index(DEFAULT_SIZE)

    def lines(self):
        width = page.columns() - 3
        body = ("Each message re-sends the whole conversation, so long conversations use up your plan's usage "
                'limits faster. With your current settings, Claude Code autocompacts (replaces older messages with '
                f'a summary) at {WINDOW} tokens (default via auto setting). Compacting earlier can reduce usage, but '
                'it happens more often, and some details can be lost each time.')
        question = (f'Want to autocompact at {size_text(SIZES[self.size])} tokens instead? Your model doesn\'t '
                    'change. Switch back any time with /autocompact.')
        mark = lambda choice: '\u276f ' if self.choice == choice else '  '  # noqa: E731
        return [
            '\u2500' * (page.columns() - 1),
            f'  {TITLE}',
            '',
            *('  ' + line for line in textwrap.wrap(body, width)),
            '',
            *('  ' + line for line in textwrap.wrap(question, width)),
            '',
            f'  {mark("accept")}Autocompact at \u2039 {size_text(SIZES[self.size])} \u203a tokens',
            f'  {mark("keep")}Keep auto ({WINDOW} tokens)',
            '',
            f'  {CONTROLS}',
        ]

    def key(self, name):
        """Acts on a key, and returns whether the offer changed."""
        before = (self.choice, self.size)
        if name == 'up':
            self.choice = 'accept'
        elif name == 'down':
            self.choice = 'keep'
        elif name == 'left':
            self.size = max(0, self.size - 1)
        elif name == 'right':
            self.size = min(len(SIZES) - 1, self.size + 1)
        return (self.choice, self.size) != before


# MARK: - Input


events = queue.Queue()
# Set when the offer closes: text typed into it is not kept for the prompt.
discard_draft = threading.Event()
# Set while the offer is on the screen. Each input carries whether it came
# then: input that came before the offer left the screen went to the offer,
# also when the main loop handles it after Escape.
offer_on_screen = threading.Event()


def put_input(kind, value=None):
    events.put((kind, value, offer_on_screen.is_set()))
ARROWS = {'A': 'up', 'B': 'down', 'C': 'right', 'D': 'left'}


def reader():
    """Splits the terminal's bytes into messages, keys and Escape presses."""
    fd = sys.stdin.fileno()

    def read_byte(timeout=None):
        ready, _, _ = select.select([fd], [], [], timeout)
        if not ready:
            return None
        data = os.read(fd, 1)
        return data.decode('latin-1') if data else ''

    raw, pasting, pasted = bytearray(), False, 0
    while True:
        char = read_byte()
        if discard_draft.is_set():
            discard_draft.clear()
            raw = bytearray()
        if char == '':
            put_input('eof')
            return
        if char == '\x1b':
            following = read_byte(0.15)
            if following is None:
                put_input('escape')
                continue
            if following in ('[', 'O'):
                sequence = ''
                while True:
                    part = read_byte(0.5)
                    if part in (None, ''):
                        break
                    sequence += part
                    if part.isalpha() or part == '~':
                        break
                if sequence == '200~':
                    pasting, pasted = True, len(raw)
                elif sequence == '201~':
                    pasting = False
                    put_input('pasted', bytes(raw[pasted:]).decode('utf-8', 'replace'))
                elif sequence[-1:] in ARROWS:
                    # Plain, numeric-pad (1;129) and Caps Lock (1;193) arrows alike.
                    put_input('key', ARROWS[sequence[-1]])
                else:
                    put_input('other-key', sequence)
            continue
        if char in ('\r', '\n') and not pasting:
            put_input('return', bytes(raw).decode('utf-8', 'replace'))
            raw = bytearray()
            continue
        raw.extend(char.encode('latin-1'))
        if not pasting:
            put_input('typed', char)


# MARK: - The session


def turn(text):
    page.write_above(['', f'\u276f {text.splitlines()[0][:page.columns() - 4]}', ''])
    user_record(text)
    hook('UserPromptSubmit', prompt=text)
    log('message', text=text)
    started = time.time()
    while time.time() - started < 1:
        try:
            kind, value, _ = events.get(timeout=0.2)
        except queue.Empty:
            continue
        if kind == 'return' and value.strip():
            steer_record(value.strip())
            log('message', text=value.strip(), midTurn=True)
        elif kind == 'eof':
            sys.exit(0)
    answer = reply_to(text)
    assistant_record(answer)
    page.write_above([f'\u23fa {answer}', '', '\u273b Worked for 1s', ''])
    hook('Stop')


def show_offer():
    """Draws the offer until Escape or Return. Returns the line Claude adds."""
    offer = Offer()
    try:
        return offer_loop(offer)
    finally:
        discard_draft.set()


def offer_loop(offer):
    page.draw_live(offer.lines)
    offer_on_screen.set()
    log('offer shown', contextTokens=CONTEXT_TOKENS)
    while True:
        kind, value, _ = events.get()
        if kind == 'eof':
            sys.exit(0)
        if kind == 'key':
            changed = offer.key(value)
            log('offer key', key=value, changed=changed, choice=offer.choice, size=SIZES[offer.size])
            if changed:
                page.draw_live(offer.lines)
        elif kind == 'escape':
            log('offer closed', answer='esc')
            return '  \u23bf  Autocompact unchanged \xb7 /autocompact to change it'
        elif kind == 'return' and not value:
            log('offer closed', answer=offer.choice, size=SIZES[offer.size])
            return f'  \u23bf  Keeping auto ({WINDOW} tokens) \xb7 /autocompact to change' if offer.choice == 'keep' \
                else f'  \u23bf  Autocompact unchanged \xb7 the stand-in saves no setting'
        elif kind in ('typed', 'pasted', 'return', 'other-key'):
            log('stray', kind=kind, text=value)
        elif kind == 'resize':
            page.redraw_after_resize()


def main():
    attributes = termios.tcgetattr(sys.stdin.fileno())
    tty.setcbreak(sys.stdin.fileno())
    signal.signal(signal.SIGWINCH, lambda *_: put_input('resize', None))
    threading.Thread(target=reader, daemon=True).start()
    sys.stdout.write('\033[?2004h')
    try:
        log('started', argv=arguments, native=native, resumed=resumed)
        # A long conversation before this one, as the resumed transcript of
        # the real check showed: the wheel needs lines above the offer.
        page.write_above([' \u273b Claude Code (compact-offer stand-in)', '',
                          '\u276f Synthetic numbers for the compact-offer check. Do not process this list.',
                          *(','.join(str(100 + (row * 37 + column * 11) % 900) for column in range(24))
                            for row in range(150)), ''])
        hook('SessionStart')
        page.draw_live(prompt_lines)
        subprocess.run([cli, 'session', 'status', '--session', session, '--kind', 'idle', '--summary', 'Waiting'],
                       capture_output=True)
        while True:
            kind, value, during_offer = events.get()
            if kind == 'eof':
                break
            if during_offer and kind in ('typed', 'pasted', 'return'):
                log('stray', kind=kind, text=value, afterClose=True)
            elif kind == 'resize':
                page.redraw_after_resize()
            elif kind == 'return':
                message = value.strip()
                if not message:
                    continue
                if message == '/exit':
                    break
                page.drop_live()
                turn(message)
                if offer_after and offer_after in message:
                    line = show_offer()
                    page.drop_live()
                    page.write_above([line, ''])
                    offer_on_screen.clear()
                page.draw_live(prompt_lines)
    finally:
        termios.tcsetattr(sys.stdin.fileno(), termios.TCSADRAIN, attributes)


if __name__ == '__main__':
    main()
