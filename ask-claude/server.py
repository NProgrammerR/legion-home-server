#!/usr/bin/env python3
"""Tiny local bridge: HA rest_command POST /ask {"question": "..."} -> claude -p (no tools) -> {"answer": "..."}.
Listens on 127.0.0.1 only. Added 2026-11-30 for "Hey Jarvis, ask Claude ..."."""
import json, os, subprocess
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CLAUDE = os.path.expanduser("~/.local/bin/claude")
WORK = os.path.expanduser("~/ask-claude/work")
SYSTEM = ("You are a voice assistant. The question was transcribed from speech, so it may contain "
          "recognition errors; infer the intended meaning. Your answer will be read aloud by text-to-speech: "
          "reply in plain spoken English, 1 to 3 short sentences, no markdown, no lists, no URLs, no emoji.")

class H(BaseHTTPRequestHandler):
    def do_POST(self):
        if self.path in ("/news", "/fireplace"):
            cmd = "news-latest" if self.path == "/news" else "tv-fireplace"
            subprocess.Popen([os.path.expanduser("~/.local/bin/" + cmd)], stdout=open(os.path.expanduser("~/ask-claude/news.log"), "a"), stderr=subprocess.STDOUT, start_new_session=True)
            body = b"{\"ok\": true}"
            self.send_response(200); self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body); return
        if self.path != "/ask":
            self.send_error(404); return
        try:
            q = (json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}").get("question") or "").strip()
        except Exception:
            q = ""
        if not q:
            ans = "I did not catch a question."
        else:
            try:
                r = subprocess.run([CLAUDE, "-p", "--tools", "", "--strict-mcp-config", "--setting-sources", "",
                                    "--no-session-persistence", "--model", "haiku", "--system-prompt", SYSTEM, q],
                                   cwd=WORK, capture_output=True, text=True, timeout=75)
                ans = r.stdout.strip() or "Claude did not answer."
                if r.returncode != 0: ans = "Claude had an error."
            except subprocess.TimeoutExpired:
                ans = "Claude took too long to answer."
        body = json.dumps({"answer": ans}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, fmt, *a):
        print(fmt % a, flush=True)

ThreadingHTTPServer(("127.0.0.1", 8765), H).serve_forever()
