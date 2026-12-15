#!/usr/bin/env bash
# Real-window check of video and frame time in Toastty's web panels: plays
# H.264 (High and Baseline, MP4), VP9 and AV1 (WebM) test clips in a browser
# panel and in a Scratchpad, then reads two screenshots of each to tell
# whether every clip draws (not a flat green or black box) and moves. It
# also types into a large local document at 2400x1350 and reports
# edit-to-frame and frame interval, as the DMA-BUF renderer change measured
# them (WebKitRendererSelection.swift).
#
# The GL paths this checks run only on a real display: Broadway renders in
# software and never shows the fault. A Toastty window opens on the current
# display for about 40 seconds and takes focus; it is a runtime-isolated
# instance, so the user's Toastty is never touched. HOME is the real one, as
# for a user (GStreamer's plugin registry lives there).
#
# Build first: scripts/linux/build.sh --product toastty-linux
# Usage: scripts/linux/web-video-check.sh [--out DIR] [VAR=value ...]
#   VAR=value  extra environment for the app, e.g. WEBKIT_GST_DISABLE_GL_SINK=0
#              to see the GL sink's fault again
#   --out DIR  output (default: artifacts/web-video-check/<timestamp>/)
# Needs ffmpeg with libx264, libvpx-vp9 and libaom-av1, and python3-pil.
# Output: screenshots, app.log, plugins.txt (GStreamer plugins each web
# process loaded) and report.txt. Exit 0 when every clip draws and moves in
# both panels, 1 otherwise.
set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
out="$repo_root/artifacts/web-video-check/$(date +%Y%m%d-%H%M%S)"
extra_env=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) out="$2"; shift 2 ;;
    *=*) extra_env+=("$1"); shift ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
app="$repo_root/linux/.build/debug/toastty-linux"
[[ -x "$app" ]] || { echo "build first: scripts/linux/build.sh --product toastty-linux" >&2; exit 2; }
[[ -n "${WAYLAND_DISPLAY:-}${DISPLAY:-}" ]] || { echo "needs a real display" >&2; exit 2; }
mkdir -p "$out/clips" "$out/home"

# Clips: 6 s of a moving test pattern with a frame counter, 480x270.
src="testsrc2=size=480x270:rate=30:duration=6"
encode() { ffmpeg -loglevel error -y -f lavfi -i "$src" "$@" || { echo "ffmpeg failed: $*" >&2; exit 2; }; }
encode -c:v libx264 -profile:v high -b:v 150k -pix_fmt yuv420p -movflags +faststart "$out/clips/h264-high.mp4"
encode -c:v libx264 -profile:v baseline -b:v 150k -pix_fmt yuv420p -movflags +faststart "$out/clips/h264-base.mp4"
encode -c:v libvpx-vp9 -b:v 150k -pix_fmt yuv420p "$out/clips/vp9.webm"
encode -c:v libaom-av1 -cpu-used 8 -b:v 150k -pix_fmt yuv420p "$out/clips/av1.webm"

# One self-contained page (data: URLs, under the Scratchpad's 1 MiB limit).
# A magenta outline marks each tile for the screenshot reader.
python3 - "$out" <<'PY'
import base64, pathlib, sys
out = pathlib.Path(sys.argv[1])
clips = [("A", "H.264 High (MP4)", "h264-high.mp4", "video/mp4"), ("B", "H.264 Baseline (MP4)", "h264-base.mp4", "video/mp4"),
         ("C", "VP9 (WebM)", "vp9.webm", "video/webm"), ("D", "AV1 (WebM)", "av1.webm", "video/webm")]
tiles = "".join(
    f'<figure><figcaption><b>{key}.</b> {label}</figcaption><video muted autoplay loop playsinline width="480" height="270" '
    f'src="data:{mime};base64,{base64.b64encode((out / "clips" / name).read_bytes()).decode()}"></video></figure>'
    for key, label, name, mime in clips)
(out / "video.html").write_text(
    '<!doctype html><html><head><meta charset="utf-8"><title>Video check</title><style>'
    'body{font:14px system-ui,sans-serif;margin:16px;background:#1e1e1e;color:#eee}'
    '.grid{display:grid;grid-template-columns:repeat(2,480px);gap:24px}figure{margin:0}'
    'video{display:block;background:#000;outline:3px solid #f0f}</style></head><body><h2>Video check</h2>'
    f'<div class="grid">{tiles}</div><script>window.videoStatus=()=>[...document.querySelectorAll("video")].map('
    'v=>({readyState:v.readyState,time:+v.currentTime.toFixed(2),error:v.error&&v.error.code}))</script></body></html>')
PY

# The frame-time benchmark document and probes.
python3 - "$out/bench.md" <<'PY'
import random, sys
random.seed(1)
words = ["alpha", "beta", "gamma", "render", "frame", "panel", "webkit", "video", "**bold**", "`code`"]
lines = ["# Benchmark", ""]
for section in range(60):
    lines += [f"## Section {section}"] + [" ".join(random.choice(words) for _ in range(28)) + "\n" for _ in range(6)]
    lines += ["```swift", "let x = 1", "```", ""]
open(sys.argv[1], "w").write("\n".join(lines))
PY
bench='(() => { const el = document.querySelector(".cm-content"); if (!el) return "no editor"; el.focus(); const sel = getSelection(); const line = el.querySelectorAll(".cm-line")[8]; const r = document.createRange(); r.selectNodeContents(line); r.collapse(false); sel.removeAllRanges(); sel.addRange(r); const P = window.__p = {lat: [], frames: [], done: false}; let last = performance.now(); const tick = (t) => { P.frames.push(t - last); last = t; if (!P.done) requestAnimationFrame(tick); }; requestAnimationFrame(tick); let n = 0; const id = setInterval(() => { if (n++ >= 90) { clearInterval(id); setTimeout(() => P.done = true, 300); return; } const t0 = performance.now(); document.execCommand(n % 2 ? "delete" : "insertText", false, "q"); requestAnimationFrame(() => requestAnimationFrame(() => P.lat.push(performance.now() - t0))); }, 33); return "started"; })()'
report='(() => { const p = window.__p; const s = a => { const b = [...a].sort((x,y)=>x-y); return {n: b.length, p50: +b[Math.floor(b.length/2)].toFixed(1), p95: +b[Math.floor(b.length*0.95)].toFixed(1)}; }; return JSON.stringify({done: p.done, editToFrame: s(p.lat), frameInterval: s(p.frames.slice(1))}); })()'

port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
python3 -m http.server "$port" --bind 127.0.0.1 --directory "$out" > "$out/http.log" 2>&1 &
http_pid=$!
cat > "$out/smoke.txt" <<EOF
wait 800
resize 2400 1350
right-panel-width 1300
browser-open http://127.0.0.1:$port/video.html
web-wait ready
wait 5000
web-eval JSON.stringify(window.videoStatus())
screenshot $out/browser-1.png
wait 1500
screenshot $out/browser-2.png
scratchpad-open $out/video.html Video check
web-wait ready
wait 5000
screenshot $out/scratchpad-1.png
wait 1500
screenshot $out/scratchpad-2.png
doc-open $out/bench.md
web-wait ready
web-command local-document.edit
wait 1200
web-eval $bench
wait 4500
web-eval $report
quit
EOF

env -i PATH=/usr/local/bin:/usr/bin:/bin HOME="$HOME" LANG=C.UTF-8 SHELL=/bin/bash TERM=xterm-256color \
  XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR" WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-}" DISPLAY="${DISPLAY:-}" \
  DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS:-}" XDG_SESSION_TYPE="${XDG_SESSION_TYPE:-}" \
  GSETTINGS_BACKEND=memory TOASTTY_LINUX_NON_UNIQUE=1 \
  TOASTTY_RUNTIME_HOME="$out/runtime-home" TOASTTY_SOCKET_PATH="$out/s.sock" \
  TOASTTY_LINUX_EPHEMERAL_BROWSER=1 TOASTTY_LINUX_SMOKE_SCRIPT="$out/smoke.txt" TOASTTY_LINUX_AUTOMATION_ROOT="$repo_root" \
  "${extra_env[@]}" "$app" > "$out/app.log" 2>&1 &
app_pid=$!
# While the Scratchpad plays: the GStreamer plugins each web process loaded.
( sleep 18
  descendants() { for c in $(cat /proc/$1/task/*/children 2>/dev/null); do echo "$c"; descendants "$c"; done; }
  for p in $(descendants $app_pid); do
    [[ "$(cat /proc/$p/comm 2>/dev/null)" == WebKitWebProces ]] || continue
    echo "$p: $(grep -oE 'libgst[a-z0-9]+\.so' /proc/$p/maps 2>/dev/null | sort -u | tr '\n' ' ')"
  done > "$out/plugins.txt" ) &
plugins_pid=$!
wait $app_pid; app_status=$?
wait $plugins_pid
kill $http_pid 2>/dev/null; wait $http_pid 2>/dev/null

python3 - "$out" "$app_status" <<'PY' | tee "$out/report.txt"
import json, pathlib, re, sys
from PIL import Image, ImageChops, ImageStat
out, app_status = pathlib.Path(sys.argv[1]), int(sys.argv[2])
names = ["A H.264 High", "B H.264 Baseline", "C VP9", "D AV1"]

def tiles(img):
    """The insides of the magenta-outlined tiles, in reading order."""
    px, (w, h) = img.load(), img.size
    magenta = lambda c: c[0] > 200 and c[1] < 60 and c[2] > 200
    edges = []
    for y in range(h):
        x = 0
        while x < w:
            if magenta(px[x, y]):
                x0 = x
                while x < w and magenta(px[x, y]): x += 1
                if x - x0 >= 400: edges.append((x0, x, y))
            x += 1
    rects, used = [], set()
    for x0, x1, y in edges:  # a top edge pairs with the next edge of the same span 200+ rows below
        if (x0, y) in used: continue
        below = [e for e in edges if e[0] == x0 and e[1] == x1 and e[2] - y > 200]
        if below:
            bottom = min(e[2] for e in below)
            used.update((x0, yy) for yy in range(y, bottom + 4))
            rects.append((x0 + 4, y + 4, x1 - 4, bottom - 1))
    return sorted(rects, key=lambda r: (r[1] // 50, r[0]))

ok = app_status == 0
if not ok: print(f"FAIL app exited with {app_status}")
for view in ["browser", "scratchpad"]:
    try:
        a, b = (Image.open(out / f"{view}-{i}.png").convert("RGB") for i in (1, 2))
    except OSError as error:
        print(f"FAIL {view}: {error}"); ok = False; continue
    found = tiles(a)
    if len(found) != 4:
        print(f"FAIL {view}: found {len(found)} of 4 video tiles"); ok = False
    for name, rect in zip(names, found):
        first, second = a.crop(rect), b.crop(rect)
        stat = ImageStat.Stat(first)
        flat = max(stat.stddev) < 8
        moving = sum(ImageStat.Stat(ImageChops.difference(first, second)).mean) > 1
        mean = [round(v) for v in stat.mean]
        good = not flat and moving
        ok &= good
        print(f"{'PASS' if good else 'FAIL'} {view} {name}: {'flat ' + str(mean) if flat else 'picture'}, {'moving' if moving else 'still'}")
log = (out / "app.log").read_text(errors="replace")
evals = re.findall(r"web-eval => (.*)", log)
for line in evals:
    try:
        value = json.loads(json.loads(line))
    except (ValueError, TypeError):
        continue
    if isinstance(value, list): print(f"browser video status: {json.dumps(value)}")
    elif isinstance(value, dict) and "editToFrame" in value: print(f"frame time at 2400x1350: {json.dumps(value)}")
print("RESULT", "PASS" if ok else "FAIL", out)
sys.exit(0 if ok else 1)
PY
