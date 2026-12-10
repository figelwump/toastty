"""An iPhone for a live check: the iOS app in a simulator, paired with the
check's own Toastty instance, which the check drives as it drives the Mac.

The phone app reaches the instance over loopback. A small proxy adds the
Tailscale login that a real phone's connection has, and the app takes a
seeded device credential. Both need code that the app does not ship:
`install` writes it into the iOS sources (live-phone/app-hook.patch and a UI
test that follows the check), so it runs only in the disposable worktree of
a remote run. Nothing of it reaches a commit.
"""

import base64
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import threading
import time
import urllib.request
import uuid

HERE = Path(__file__).resolve().parent
PARTS = HERE / 'live-phone'
WORKTREE = HERE.parents[1]
DRIVER = 'ToasttyMobileLiveDriverUITests'
PHONE_NAME = 'Check iPhone'
SIMULATOR_NAME = 'Toastty Live Phone'
# The button over the messages that a chat did not load yet.
EARLIER = 'Load earlier activity'
SIMULATOR_TEMPLATE = os.environ.get('TOASTTY_IOS_SIMULATOR_TEMPLATE_NAME', 'Toastty Remote Template')

PROXY = r'''
const http = require('http');
const net = require('net');
const [listenPort, targetPort, identity] = [Number(process.argv[2]), Number(process.argv[3]), process.argv[4]];
const log = (line) => process.stdout.write(line + '\n');
const server = http.createServer((request, response) => {
  const headers = { ...request.headers, 'tailscale-user-login': identity, host: `127.0.0.1:${targetPort}` };
  const upstream = http.request({ host: '127.0.0.1', port: targetPort, method: request.method, path: request.url, headers },
    (answer) => {
      log(`${request.method} ${request.url} ${answer.statusCode}`);
      response.writeHead(answer.statusCode, answer.headers);
      answer.pipe(response);
    });
  upstream.on('error', (error) => { log(`${request.method} ${request.url} error ${error.message}`); response.destroy(); });
  request.pipe(upstream);
});
server.on('upgrade', (request, socket, head) => {
  const upstream = net.connect(targetPort, '127.0.0.1', () => {
    const headers = { ...request.headers, 'tailscale-user-login': identity, host: `127.0.0.1:${targetPort}` };
    let text = `${request.method} ${request.url} HTTP/1.1\r\n`;
    for (const [key, value] of Object.entries(headers)) text += `${key}: ${value}\r\n`;
    upstream.write(text + '\r\n');
    if (head.length) upstream.write(head);
    log(`UPGRADE ${request.url}`);
    upstream.pipe(socket);
    socket.pipe(upstream);
  });
  upstream.on('error', () => socket.destroy());
  socket.on('error', () => upstream.destroy());
});
server.listen(listenPort, '127.0.0.1', () => log(`proxy ${listenPort} -> ${targetPort}`));
'''


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def install(worktree=WORKTREE):
    """Adds the pairing hook and the UI test to the iOS sources of a remote
    run's disposable worktree."""
    require('/toastty-remote-gui/worktrees/' in f'{worktree}/',
            f'The phone changes the iOS sources: run it only in a remote run\'s disposable worktree, not in {worktree}')
    test = worktree / 'ios/Tests/ToasttyMobileUITests' / f'{DRIVER}.swift'
    if test.exists():
        return
    done = subprocess.run(['git', 'apply', '--recount', str(PARTS / 'app-hook.patch')], cwd=worktree,
                          capture_output=True, text=True)
    require(done.returncode == 0, f'live-phone/app-hook.patch does not apply any more: {done.stderr}')
    shutil.copyfile(PARTS / f'{DRIVER}.swift', test)


def remove_lost_simulators():
    """Deletes the simulators of checks that were stopped before their
    cleanup. A simulator's name ends with its check's process ID."""
    listed = json.loads(subprocess.run(['xcrun', 'simctl', 'list', 'devices', '-j'], capture_output=True, text=True,
                                       check=True, timeout=60).stdout)
    for device in (device for devices in listed['devices'].values() for device in devices):
        name, _, owner = device['name'].rpartition(' ')
        if name == SIMULATOR_NAME and owner.isdigit() and not is_running(int(owner)):
            for action in ('shutdown', 'delete'):
                subprocess.run(['xcrun', 'simctl', action, device['udid']], check=False, capture_output=True, timeout=120)


def is_running(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        pass
    return True


class Device:
    """The phone's entry in the instance's paired devices."""

    def __init__(self, login):
        self.id = str(uuid.uuid4()).upper()
        self.token = base64.urlsafe_b64encode(os.urandom(32)).decode().rstrip('=')
        self.login = login

    def records(self):
        device = dict(id=self.id, name=PHONE_NAME, scopes=['read', 'send'], authKind='native',
                      tailscaleLogin=self.login, createdAt=0, permissionApprovalEnabled=True)
        credential = dict(credentialHash=hashlib.sha256(self.token.encode()).hexdigest(), deviceID=self.id, issuedAt=0)
        return device, credential


def save_devices(runtime_home, devices):
    """The instance's paired devices, before it starts."""
    folder = runtime_home / 'remote-access'
    folder.mkdir(parents=True, exist_ok=True)
    records = [device.records() for device in devices]
    (folder / 'devices.json').write_text(json.dumps(dict(
        devices=[device for device, _ in records], credentials=[credential for _, credential in records],
        nativePairingFailures=[])))


class Element:
    """One element of the phone's screen, and the elements inside it."""

    def __init__(self, record, inside):
        self.record, self.inside = record, inside
        self.x, self.y, self.width, self.height = record['frame']

    @property
    def text(self):
        """The text that the element shows, also inside it, once each."""
        seen = []
        for record in [self.record, *self.inside]:
            for part in (record['label'], record['value']):
                if part and part not in seen:
                    seen.append(part)
        return '\n'.join(seen)

    @property
    def enabled(self):
        return self.record['enabled']


class Phone:
    """The phone app, which follows this check's commands."""

    def __init__(self, root, artifacts, device, gateway_port, proxy_port):
        self.root, self.artifacts, self.device = root, artifacts, device
        self.gateway_port, self.proxy_port = gateway_port, proxy_port
        self.origin = f'http://127.0.0.1:{proxy_port}'
        self.frames = artifacts / 'frames'
        self.starts = 0
        self.proxy = self.process = self.simulator = None
        self.failure = None
        self.ready = threading.Event()

    # MARK: Start and end

    def start(self):
        """Builds and starts the phone app in the background: that takes
        minutes. The first command waits for it."""
        host = {key: value for key, value in os.environ.items() if not key.startswith('TOASTTY_')}
        node = shutil.which('node') or next((path for path in ('/opt/homebrew/bin/node', '/usr/local/bin/node')
                                             if Path(path).is_file()), None)
        require(node, 'node is not installed on the remote host')
        host['PATH'] = f'{Path(node).parent}:{host.get("PATH", "/usr/bin:/bin")}'
        install()
        script = self.root / 'phone-proxy.js'
        script.write_text(PROXY)
        self.proxy = subprocess.Popen([node, str(script), str(self.proxy_port), str(self.gateway_port), self.device.login],
                                      stdout=open(self.artifacts / 'phone-proxy.log', 'w'), stderr=subprocess.STDOUT)
        threading.Thread(target=self._build_and_run, args=(node, host), daemon=True).start()

    def _build_and_run(self, node, host):
        try:
            remove_lost_simulators()
            name = f'{SIMULATOR_NAME} {os.getpid()}'
            self.simulator = subprocess.run(['xcrun', 'simctl', 'clone', SIMULATOR_TEMPLATE, name],
                                            capture_output=True, text=True, check=True, timeout=300).stdout.strip()
            subprocess.run(['xcrun', 'simctl', 'boot', self.simulator], check=True, timeout=300)
            subprocess.run(['xcrun', 'simctl', 'bootstatus', self.simulator, '-b'], check=True, timeout=600, capture_output=True)
            environment = dict(host, TUIST_TOASTTY_MOBILE_GATEWAY_URL=self.origin)
            self.log = open(self.artifacts / 'phone-xcodebuild.log', 'w')
            subprocess.run([node, 'ios/scripts/toastty-ios.mjs', 'generate'], cwd=WORKTREE, env=environment,
                           stdout=self.log, stderr=subprocess.STDOUT, check=True, timeout=900)
            credential = base64.b64encode(json.dumps(dict(
                gatewayURL=self.origin, deviceID=self.device.id, deviceName=PHONE_NAME,
                token=self.device.token)).encode()).decode()
            environment.update(TEST_RUNNER_TOASTTY_MOBILE_PROBE_CREDENTIAL=credential)
            self.environment = environment
            subprocess.run(self._xcodebuild('build-for-testing'), cwd=WORKTREE, env=environment,
                           stdout=self.log, stderr=subprocess.STDOUT, check=True, timeout=1800)
            self._run_app()
        except Exception as error:  # noqa: BLE001 - the first command reports it
            self.failure = repr(error)
        self.ready.set()

    def _xcodebuild(self, action, *arguments):
        return ['xcodebuild', action, '-workspace', 'ios/ToasttyMobile.xcworkspace', '-scheme', 'ToasttyMobileApp',
                '-configuration', 'Debug', '-destination', f'platform=iOS Simulator,id={self.simulator}',
                '-derivedDataPath', str(self.root / 'phone-dd'), 'ONLY_ACTIVE_ARCH=YES', *arguments]

    def _run_app(self):
        """Starts the phone app and the test that follows the commands."""
        self.starts += 1
        self.number = 0
        self.commands = self.root / f'phone-commands-{self.starts}'
        self.commands.mkdir()
        self.environment['TEST_RUNNER_TOASTTY_MOBILE_PROBE_COMMANDS'] = str(self.commands)
        self.process = subprocess.Popen(self._xcodebuild(
            'test-without-building', '-resultBundlePath', str(self.root / f'phone-{self.starts}.xcresult'),
            '-parallel-testing-enabled', 'NO', '-collect-test-diagnostics', 'never',
            f'-only-testing:ToasttyMobileUITests/{DRIVER}',
        ), cwd=WORKTREE, env=self.environment, stdout=self.log, stderr=subprocess.STDOUT)

    def stop(self):
        try:
            if self.process is not None and self.process.poll() is None:
                self.ask('quit', timeout=30)
                self.process.wait(timeout=120)
        except Exception:  # noqa: BLE001 - the run is over
            pass
        for process in (self.process, self.proxy):
            if process is not None and process.poll() is None:
                process.kill()
        if self.simulator:
            for action in ('shutdown', 'delete'):
                subprocess.run(['xcrun', 'simctl', action, self.simulator], check=False, capture_output=True, timeout=120)

    def call(self, method, path, body=None):
        """A request with the phone's own credential, beside the app."""
        request = urllib.request.Request(self.origin + path, method=method, data=None if body is None else json.dumps(body).encode())
        request.add_header('Authorization', f'Bearer {self.device.token}')
        request.add_header('Content-Type', 'application/json')
        with urllib.request.urlopen(request, timeout=30) as response:
            return json.loads(response.read() or b'null')

    # MARK: Commands

    def ask(self, name, timeout=90, **arguments):
        require(self.ready.wait(timeout=2400), 'The phone app was not built in time')
        require(self.failure is None, f'The phone app did not start: {self.failure}')
        if self.process.poll() is not None and self.starts < 5 and name != 'quit':
            # A fault of the driver, such as a lost app, ends its test.
            self._run_app()
            self.open_coordinator()
        self.number += 1
        request = self.commands / f'{self.number}.request'
        answer = self.commands / f'{self.number}.answer'
        temporary = request.with_suffix('.writing')
        temporary.write_text(json.dumps(dict(name=name, **arguments)))
        os.replace(temporary, request)
        # The first answer also waits for the app's launch.
        deadline = time.time() + (300 if self.number == 1 else timeout)
        while not answer.exists():
            require(self.process.poll() is None, 'The phone\'s test ended; see phone-xcodebuild.log')
            require(time.time() < deadline, f'The phone did not answer: {name} {arguments}')
            time.sleep(0.05)
        result = json.loads(answer.read_text())
        require('error' not in result, f'The phone could not {name} {arguments}: {result.get("error")}')
        return result

    def elements(self):
        records = self.ask('tree')['elements']
        found = []
        for index, record in enumerate(records):
            end = index + 1
            while end < len(records) and records[end]['depth'] > record['depth']:
                end += 1
            found.append(Element(record, records[index + 1:end]))
        return found

    def find(self, identifier, elements=None):
        """The element with that identifier; of several, the one that a
        finger can reach."""
        matches = [e for e in elements or self.elements() if e.record['id'] == identifier]
        return next((e for e in matches if self._is_shown(e)), matches[0] if matches else None)

    def exists(self, identifier):
        return self.find(identifier) is not None

    def texts(self, identifier):
        element = self.find(identifier)
        return element.text if element else ''

    def wait(self, identifier, timeout=60):
        deadline = time.time() + timeout
        while time.time() < deadline:
            element = self.find(identifier)
            if element:
                return element
            time.sleep(0.5)
        raise AssertionError(f'The phone does not show {identifier}')

    def wait_gone(self, identifier, timeout=60):
        deadline = time.time() + timeout
        while time.time() < deadline:
            if not self.exists(identifier):
                return
            time.sleep(0.5)
        raise AssertionError(f'The phone still shows {identifier}')

    def label(self, fragment, elements=None):
        """The first element whose own label holds `fragment`."""
        return next((e for e in elements or self.elements() if fragment in e.record['label']), None)

    def tap_element(self, element):
        self.ask('tap', x=element.x + element.width / 2, y=element.y + element.height / 2)
        time.sleep(0.5)

    def tap(self, identifier):
        """Brings the element into view and taps its middle."""
        element = self.bring(identifier)
        require(element, f'The phone does not show {identifier}')
        self.tap_element(element)

    def shot(self, name):
        path = self.frames / f'{name}.png'
        self.ask('shot', path=str(path))
        return path

    # MARK: The chat

    def _visible(self, elements):
        """The app, and the top and the bottom of the chat that nothing
        covers: the title bar, the message field, the count of waiting cards
        and Jump to latest all lie over it."""
        app = elements[0]
        covers = [e.y for e in elements if e.record['id'] in (
            'toastty-mobile-composer-input', 'toastty-waiting-cards', 'toastty-mobile-transcript-jump-latest')]
        bottom = min([app.y + app.height - 200, *(y - 8 for y in covers if y > app.y + app.height / 2)])
        return app, app.y + 125, bottom

    def _is_shown(self, element):
        return element.width > 0 and element.height > 0 and element.y > 60

    def bring(self, identifier, tries=60):
        """Scrolls the chat until the element shows: a control whole, a card
        with its top at the chat's top. An element that is not drawn is
        looked for down to the newest message, then up. `None` when it is
        nowhere."""
        direction, last, seen = 'down', None, None
        for _ in range(tries):
            elements = self.elements()
            element = self.find(identifier, elements)
            app, top, bottom = self._visible(elements)
            if element:
                if element.height > 100:
                    distance = element.y - (top + 10)
                    shown = abs(distance) < 40 or (element.y >= top and element.y + element.height <= bottom)
                else:
                    distance = element.y + element.height / 2 - (top + bottom) / 2
                    shown = top <= element.y and element.y + element.height <= bottom
                # The second: the chat's edge, which scrolls no further.
                if shown or (last is not None and abs(distance - last) < 2):
                    return element
                last = distance
                step = max(-(bottom - top) * 0.8, min((bottom - top) * 0.8, distance))
            else:
                now = [(e.record['id'], e.y) for e in elements]
                jump = self.find('toastty-mobile-transcript-jump-latest', elements)
                if jump and seen is None:
                    seen = now
                    self.tap_element(jump)
                    time.sleep(1)
                    continue
                earlier = self.label(EARLIER, elements)
                if earlier and earlier.y > top:
                    # The chat loaded only its newest messages.
                    self.tap_element(earlier)
                    time.sleep(2)
                    seen = None if seen is None else []
                    continue
                if now == seen:
                    if direction == 'up':
                        return None  # The chat's top.
                    direction = 'up'
                    now = []
                seen, last = now, None
                step = (bottom - top) * (0.75 if direction == 'down' else -0.75)
            # At the left margin, where no control lies over the chat.
            x, start = app.x + 24, (top + bottom) / 2 + step / 2
            self.ask('drag', x=x, y=start, toX=x, toY=start - step)
            time.sleep(0.5)
        return self.find(identifier)

    def open_coordinator(self):
        """Opens the Coordinator tab, which shows once the app has the Mac's
        tasks."""
        deadline = time.time() + 180
        while time.time() < deadline:
            # The tab bar is at the bottom; 9 is a button.
            tabs = [e for e in self.elements() if e.record['label'].startswith('Coordinator') and e.record['type'] == 9]
            if tabs:
                self.tap_element(max(tabs, key=lambda e: e.y))
                if self.exists('toastty-mobile-coordinator-title'):
                    return
            time.sleep(1)
        raise AssertionError('The phone does not show the coordinator\'s chat')
