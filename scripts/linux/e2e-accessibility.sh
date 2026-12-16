#!/usr/bin/env bash
# End-to-end check that toastty-linux survives an accessibility client, such
# as a screen reader or an AT-SPI script, while chat messages with links come
# and go. GTK registers a label with links twice and aborts the app on a later
# `GetItems` request, unless `Gtk.markupLabel` makes the links first.
#
# GTK has no accessibility on Broadway, so this runs on a private headless
# sway display with its own D-Bus session, never the live session. It reports
# SKIP and passes when sway, the AT-SPI bus launcher or PyGObject is missing.
# Build first: scripts/linux/build.sh --product toastty-linux --product toastty
# Usage: scripts/linux/e2e-accessibility.sh   (exit status 0 when every check passes)
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
B=${TOASTTY_LINUX_E2E_BIN:-$REPO/linux/.build/debug}
[ -x "$B/toastty-linux" ] || { echo "toastty-linux is not built in $B" >&2; exit 1; }

if [[ "${1:-}" != --inside ]]; then
  for tool in sway dbus-run-session dbus-daemon prlimit; do
    command -v "$tool" >/dev/null || { echo "SKIP accessibility check ($tool is not installed)"; exit 0; }
  done
  [[ -x /usr/lib/at-spi-bus-launcher || -x /usr/libexec/at-spi-bus-launcher ]] \
    || { echo "SKIP accessibility check (at-spi-bus-launcher is not installed)"; exit 0; }
  PATH=/usr/bin:/bin python3 -c 'from gi.repository import Gio' 2>/dev/null \
    || { echo "SKIP accessibility check (PyGObject is not installed)"; exit 0; }
  WORK=$(mktemp -d "${XDG_RUNTIME_DIR:-/tmp}/tta11y.XXXX")
  trap '[[ "${TOASTTY_LINUX_E2E_KEEP:-0}" == 1 ]] && echo "kept $WORK" || rm -rf "$WORK"' EXIT
  mkdir -p "$WORK/rt" "$WORK/home/.toastty" "$WORK/bin"; chmod 700 "$WORK/rt"
  # dbus-daemon, because the AT-SPI bus cannot start through dbus-broker
  # without its own systemd user session.
  env -i PATH=/usr/local/bin:/usr/bin:/bin HOME="$WORK/home" CFFIXED_USER_HOME="$WORK/home" \
    XDG_RUNTIME_DIR="$WORK/rt" XDG_CONFIG_HOME="$WORK/home/.config" XDG_STATE_HOME="$WORK/home/.local/state" \
    XDG_DATA_HOME="$WORK/home/.local/share" XDG_CACHE_HOME="$WORK/home/.cache" SHELL=/bin/bash \
    TERM=xterm-256color LANG=C.UTF-8 LD_LIBRARY_PATH="${LD_LIBRARY_PATH:-}" \
    ATSPI_DBUS_IMPLEMENTATION=dbus-daemon LIBGL_ALWAYS_SOFTWARE=1 GSK_RENDERER=cairo GDK_BACKEND=wayland \
    GDK_DEBUG=no-portals GSETTINGS_BACKEND=memory TOASTTY_LINUX_E2E_BIN="$B" WORK="$WORK" \
    dbus-run-session -- "${BASH_SOURCE[0]}" --inside
  exit
fi

fail=0; check() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fail=1; fi; }
SWAY_PID=""; APID=""
cleanup() { for pid in $APID $SWAY_PID; do kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; done; }
trap cleanup EXIT

# A fake Claude. As the coordinator, its transcript has messages with links.
cat > "$WORK/bin/claude" <<'AGENT'
#!/bin/bash
case "$PWD" in
*/coordinator)
  sid="11111111-2222-3333-4444-$(printf '%012d' $$)"
  dir="$HOME/.claude/projects/coordinator"; mkdir -p "$dir"; t="$dir/$sid.jsonl"
  now=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)
  printf '{"type":"user","sessionId":"%s","uuid":"u-1","parentUuid":null,"isSidechain":false,"timestamp":"%s","message":{"role":"user","content":"What needs me?"}}\n' "$sid" "$now" > "$t"
  printf '{"type":"assistant","sessionId":"%s","uuid":"a-1","parentUuid":"u-1","isSidechain":false,"timestamp":"%s","message":{"role":"assistant","model":"claude-opus-5","stop_reason":"end_turn","content":[{"type":"text","text":"Read the [first guide](https://example.com/1) and the [second guide](https://example.com/2).\\n\\n- [Third guide](https://example.com/3)\\n- [Fourth guide](https://example.com/4)"}]}}\n' "$sid" "$now" >> "$t"
  for event in SessionStart Stop; do
    printf '{"hook_event_name":"%s","session_id":"%s","transcript_path":"%s","cwd":"%s","source":"startup"}' "$event" "$sid" "$t" "$PWD" \
      | "$TOASTTY_CLI_PATH" session ingest-agent-event --source claude-hooks
  done ;;
esac
sleep 600
AGENT
chmod +x "$WORK/bin/claude"
printf '[claude]\ndisplayName = "Fake Claude"\nargv = ["%s/bin/claude"]\n' "$WORK" > "$HOME/.toastty/agents.toml"

echo 'xwayland disable' > "$WORK/sway.conf"
WLR_BACKENDS=headless WLR_RENDERER=pixman WLR_LIBINPUT_NO_DEVICES=1 sway -c "$WORK/sway.conf" > "$WORK/sway.log" 2>&1 &
SWAY_PID=$!
for _ in $(seq 100); do
  WAYLAND_DISPLAY=$(cd "$XDG_RUNTIME_DIR" && ls -d wayland-? 2>/dev/null | head -1)
  [ -n "$WAYLAND_DISPLAY" ] && break; sleep 0.1
done
[ -n "$WAYLAND_DISPLAY" ] || { echo "FAIL sway did not start"; tail -5 "$WORK/sway.log"; exit 1; }
export WAYLAND_DISPLAY

# Each dock toggle and Chat/Terminal switch makes or drops chat labels while
# the client below keeps asking.
{
  echo "wait 500"; echo "perform coordinator.open"; echo "wait 3000"
  echo "expect coordinatorRunning=true coordinatorCover=chat"
  echo "file-write $WORK/chat-shown go"
  echo "wait-file $WORK/links-seen"
  for _ in 1 2 3; do
    echo "perform coordinator.dock.toggle"; echo "wait 700"
    echo "perform coordinator.dock.toggle"; echo "wait 700"
    echo "click coordinator.panel.mode"; echo "wait 300"
    echo "click coordinator.panel.mode"; echo "wait 300"
  done
  echo "action workspace.create"; echo "wait 1000"
  echo "file-write $WORK/finished go"; echo "wait-file $WORK/may-quit"; echo "quit"
} > "$WORK/ui.script"
# A core limit of one byte: a crash here must not save a core dump.
(cd "$HOME" && exec prlimit --core=1:1 env TOASTTY_LINUX_NON_UNIQUE=1 TOASTTY_SOCKET_PATH="$WORK/s.sock" \
  TOASTTY_WORKSPACE_SYNOPSIS_COMMAND=off TOASTTY_LINUX_SMOKE_SCRIPT="$WORK/ui.script" \
  "$TOASTTY_LINUX_E2E_BIN/toastty-linux" > "$WORK/app.log" 2>&1) & APID=$!

# The client: walk the app's whole tree, as a screen reader does (GTK registers
# an object only when a client asks for it), then list the registered objects.
PATH=/usr/bin:/bin python3 - "$WORK" > "$WORK/client.log" 2>&1 <<'CLIENT'
import os, sys, time
from gi.repository import Gio, GLib
work = sys.argv[1]
session = Gio.bus_get_sync(Gio.BusType.SESSION, None)
address = session.call_sync("org.a11y.Bus", "/org/a11y/bus", "org.a11y.Bus", "GetAddress",
                            None, None, 0, -1, None).unpack()[0]
bus = Gio.DBusConnection.new_for_address_sync(
    address, Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION, None, None)
def call(name, path, interface, method):
    return bus.call_sync(name, path, interface, method, None, None, 0, 10000, None).unpack()
def items(name):
    return call(name, "/org/a11y/atspi/cache", "org.a11y.atspi.Cache", "GetItems")[0]
def walk(name, path, depth=0):
    try:
        children = call(name, path, "org.a11y.atspi.Accessible", "GetChildren")[0]
    except GLib.Error:
        return  # The object went away during the walk.
    for child_name, child_path in children:
        if child_name == name and depth < 60:
            walk(name, child_path, depth + 1)
def find_app():
    for name in call("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "ListNames")[0]:
        try:
            if name.startswith(":") and any(item[6] == "toastty-linux" for item in items(name)):
                return name
        except GLib.Error:
            pass
deadline = time.monotonic() + 100
app = None
while not app and time.monotonic() < deadline:
    app = find_app()
    time.sleep(0.1)
print("app", app, flush=True)
LABEL = 29  # ATSPI_ROLE_LABEL
lists = 0
while not os.path.exists(work + "/finished") and time.monotonic() < deadline:
    walk(app, "/org/a11y/atspi/accessible/root")
    roles = {item[6]: item[7] for item in items(app)}
    lists += 1
    if "Third guide" in roles and not os.path.exists(work + "/links-seen"):
        print("link label role", roles["Third guide"], "label" if roles["Third guide"] == LABEL else "wrong", flush=True)
        open(work + "/links-seen", "w").close()
    time.sleep(0.03)
items(app)
print("survived", lists, "lists", flush=True)
CLIENT
check "an accessibility client reads the chat's links as labels" "grep -q '^link label role .* label$' '$WORK/client.log'"
check "the app answers it while the chat comes and goes ($(grep '^survived' "$WORK/client.log"))" \
  "[ -e '$WORK/finished' ] && grep -q '^survived' '$WORK/client.log'"
touch "$WORK/may-quit"
for _ in $(seq 100); do kill -0 "$APID" 2>/dev/null || break; sleep 0.1; done
kill -9 "$APID" 2>/dev/null; wait "$APID"; RC=$?; APID=""
check "the app quits normally and its script passes" "[ $RC = 0 ] && ! grep -q '\[automation\] FAIL' '$WORK/app.log'"
[ $fail = 0 ] || { echo "app exit status $RC"; grep -E '\[automation\] FAIL|ERROR|g_variant' "$WORK/app.log" | head -8; tail -3 "$WORK/client.log"; }
exit $fail
