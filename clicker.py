#!/usr/bin/env python3
"""Phone presentation clicker for macOS.

Run this on the laptop, open the printed URL on your phone (same Wi-Fi),
and tap/swipe to change slides. Works with Keynote, PowerPoint, Google
Slides, PDF viewers -- anything that responds to the arrow keys.

No dependencies beyond Python 3. Uses AppleScript (System Events) to
send key presses, so the terminal app running this needs Accessibility
permission: System Settings > Privacy & Security > Accessibility.
"""

import json
import secrets
import socket
import subprocess
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 8765
TOKEN = secrets.token_urlsafe(8)  # only phones with the URL can control

# action -> AppleScript snippet run inside `tell application "System Events"`
ACTIONS = {
    "next": "key code 124",    # right arrow
    "prev": "key code 123",    # left arrow
    "blank": 'keystroke "b"',  # black screen in Keynote / PowerPoint / Slides
    "first": "key code 115",   # Home
    "last": "key code 119",    # End
    "esc": "key code 53",      # exit slideshow
}


def send_key(action):
    script = f'tell application "System Events" to {ACTIONS[action]}'
    r = subprocess.run(["osascript", "-e", script], capture_output=True, text=True)
    if r.returncode != 0:
        print(f"osascript failed: {r.stderr.strip()}", file=sys.stderr)
        return False
    return True


def local_ip():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("10.255.255.255", 1))  # no packet is sent
        return s.getsockname()[0]
    except OSError:
        return "127.0.0.1"
    finally:
        s.close()


PAGE = """<!doctype html>
<html lang="en"><head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="theme-color" content="#111">
<title>Clicker</title>
<style>
  * { box-sizing: border-box; -webkit-tap-highlight-color: transparent; user-select: none; -webkit-user-select: none; }
  html, body { margin: 0; height: 100%; background: #111; color: #eee;
    font-family: -apple-system, system-ui, sans-serif; overscroll-behavior: none; touch-action: manipulation; }
  body { display: flex; flex-direction: column; padding: env(safe-area-inset-top) 16px env(safe-area-inset-bottom); }
  header { display: flex; justify-content: space-between; align-items: center; padding: 14px 0; font-size: 15px; }
  #timer { font-variant-numeric: tabular-nums; font-size: 22px; font-weight: 600; }
  #status { color: #8a8; } #status.err { color: #e66; }
  button { border: 0; border-radius: 20px; color: #fff; font: inherit; cursor: pointer; }
  button:active { filter: brightness(1.4); transform: scale(.98); }
  #next { flex: 1; background: #2563eb; font-size: 34px; font-weight: 700; margin-bottom: 12px; }
  .row { display: flex; gap: 12px; margin-bottom: 12px; }
  .row button { flex: 1; height: 76px; background: #2a2a2a; font-size: 18px; }
  #prev { height: 110px; font-size: 24px; }
  .small button { height: 52px; font-size: 15px; background: #1c1c1c; }
  .flash { animation: f .25s; } @keyframes f { from { filter: brightness(1.8); } }
</style></head><body>
<header><span id="timer">00:00</span><span id="status">ready</span></header>
<button id="next" data-a="next">NEXT ▶</button>
<div class="row"><button id="prev" data-a="prev">◀ BACK</button></div>
<div class="row small">
  <button data-a="first">⏮ First</button>
  <button data-a="blank">◼ Blank</button>
  <button data-a="last">Last ⏭</button>
</div>
<div class="row small">
  <button id="t">Start timer</button>
  <button data-a="esc">Exit show</button>
</div>
<script>
const token = new URLSearchParams(location.search).get("t");
const status = document.getElementById("status");
async function send(a, el) {
  if (el) { el.classList.remove("flash"); void el.offsetWidth; el.classList.add("flash"); }
  if (navigator.vibrate) navigator.vibrate(30);
  try {
    const r = await fetch("/key?t=" + token, { method: "POST", body: JSON.stringify({ action: a }) });
    status.textContent = r.ok ? a : "error " + r.status;
    status.className = r.ok ? "" : "err";
  } catch (e) { status.textContent = "offline"; status.className = "err"; }
}
document.querySelectorAll("[data-a]").forEach(b =>
  b.addEventListener("click", () => send(b.dataset.a, b)));

// swipe anywhere: left = next, right = back
let x0 = null;
addEventListener("touchstart", e => { x0 = e.touches[0].clientX; }, { passive: true });
addEventListener("touchend", e => {
  if (x0 === null) return;
  const dx = e.changedTouches[0].clientX - x0; x0 = null;
  if (Math.abs(dx) > 60) send(dx < 0 ? "next" : "prev");
});

// presentation timer
let start = null, iv = null;
const tb = document.getElementById("t"), td = document.getElementById("timer");
tb.onclick = () => {
  if (iv) { clearInterval(iv); iv = null; tb.textContent = "Start timer"; return; }
  start = Date.now(); tb.textContent = "Stop timer";
  iv = setInterval(() => {
    const s = Math.floor((Date.now() - start) / 1000);
    td.textContent = String(Math.floor(s / 60)).padStart(2, "0") + ":" + String(s % 60).padStart(2, "0");
  }, 250);
};

// keep the phone screen awake where supported
if ("wakeLock" in navigator) {
  const lock = () => navigator.wakeLock.request("screen").catch(() => {});
  lock(); document.addEventListener("visibilitychange", () => document.visibilityState === "visible" && lock());
}
</script></body></html>
"""


class Handler(BaseHTTPRequestHandler):
    def _authorized(self):
        return parse_qs(urlparse(self.path).query).get("t", [""])[0] == TOKEN

    def _reply(self, code, body=b"", ctype="text/plain"):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if urlparse(self.path).path != "/":
            return self._reply(404, b"not found")
        if not self._authorized():
            return self._reply(403, b"Use the full URL printed in the terminal.")
        self._reply(200, PAGE.encode(), "text/html; charset=utf-8")

    def do_POST(self):
        if urlparse(self.path).path != "/key" or not self._authorized():
            return self._reply(403, b"forbidden")
        try:
            length = int(self.headers.get("Content-Length", 0))
            action = json.loads(self.rfile.read(length))["action"]
        except (ValueError, KeyError):
            return self._reply(400, b"bad request")
        if action not in ACTIONS:
            return self._reply(400, b"unknown action")
        ok = send_key(action)
        print(f"-> {action}" + ("" if ok else "  (FAILED, check Accessibility permission)"))
        self._reply(200 if ok else 500, b"ok" if ok else b"key press failed")

    def log_message(self, *args):
        pass  # keep the terminal quiet


def main():
    url = f"http://{local_ip()}:{PORT}/?t={TOKEN}"
    print("\nPresentation clicker running.")
    print(f"Open on your phone (same Wi-Fi):\n\n    {url}\n")
    try:  # optional QR code if `qrencode` is installed (brew install qrencode)
        subprocess.run(["qrencode", "-t", "ANSIUTF8", url], check=True)
    except (FileNotFoundError, subprocess.CalledProcessError):
        print("(tip: `brew install qrencode` to get a scannable QR code here)\n")
    print("Click into your presentation window on the laptop, then use the phone.")
    print("Ctrl+C to stop.\n")
    try:
        ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
    except KeyboardInterrupt:
        print("\nStopped.")


if __name__ == "__main__":
    main()
