#!/usr/bin/env python3
"""A pass-through HTTP proxy in front of the REAL Keystone that can make creates fail on demand.

Keystone itself is never replaced: every request is forwarded to it unchanged. Faults are armed through
POST /_proxy/arm {"mode": "before"|"after", "n": N}, then apply to the first N POSTs to /v3/domains and the
first N POSTs to /v3/projects (counted separately):
  before  answer 503 WITHOUT forwarding: the create never reached Keystone (Keystone starting up).
  after   forward the create (Keystone commits it) and then answer 502: the create happened, the caller
          cannot know (a lost response).
GET /_proxy/stats reports how many faults were injected. Stdlib only.
"""
import http.client, json, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LISTEN, UPSTREAM = int(sys.argv[1]), int(sys.argv[2])
FAULT_PATHS = ("/v3/domains", "/v3/projects")
lock = threading.Lock()
state = {"mode": None, "left": {}, "injected": {"before": 0, "after": 0}}
HOP = {"connection", "keep-alive", "transfer-encoding", "content-length", "proxy-connection"}


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _send(self, code, body=b"", headers=()):
        self.send_response(code)
        for k, v in headers:
            if k.lower() not in HOP:
                self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _fault(self):
        if self.command != "POST":
            return None
        path = self.path.split("?")[0].rstrip("/")
        if path not in FAULT_PATHS:
            return None
        with lock:
            if state["mode"] and state["left"].get(path, 0) > 0:
                state["left"][path] -= 1
                state["injected"][state["mode"]] += 1
                return state["mode"]
        return None

    def _log_req(self, status):
        # one line per call to the objects under test, so a run can show the exact lookup URLs the controller sent
        if self.path.startswith(("/v3/domains", "/v3/projects", "/v3/groups")):
            print("REQ %s %s -> %s (%.1fs)" % (self.command, self.path, status, time.time() - self._t0), flush=True)

    def handle_any(self):
        self._t0 = time.time()
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n) if n else b""
        if self.path.startswith("/_proxy/"):
            if self.path == "/_proxy/arm" and self.command == "POST":
                a = json.loads(body)
                with lock:
                    state["mode"] = a["mode"]
                    state["left"] = {p: int(a["n"]) for p in (a.get("paths") or FAULT_PATHS)}
                    state["injected"] = {"before": 0, "after": 0}
                return self._send(200, b"{}")
            with lock:
                return self._send(200, json.dumps(state["injected"]).encode())
        fault = self._fault()
        if fault == "before":
            self._log_req("503 injected")
            return self._send(503, b'{"error":{"code":503,"message":"injected: keystone starting"}}')
        try:
            c = http.client.HTTPConnection("127.0.0.1", UPSTREAM, timeout=120)
            c.request(self.command, self.path, body, {k: v for k, v in self.headers.items() if k.lower() not in HOP})
            r = c.getresponse()
            data = r.read()
        except Exception as e:  # real Keystone down
            return self._send(502, ('{"error":"upstream: %s"}' % e).encode())
        if fault == "after":
            self._log_req("%s committed, 502 injected" % r.status)
            return self._send(502, b'{"error":{"code":502,"message":"injected: response lost after commit"}}')
        self._log_req(r.status)
        if self.command == "DELETE" and r.status >= 400 and self.path.startswith("/v3/domains"):
            # Keystone's own error body (an error message, no credentials) so a refusal is quoted, not inferred
            print("RESP-BODY DELETE %s -> %s %s" % (self.path, r.status, data[:400].decode("utf-8", "replace").replace("\n", " ")), flush=True)
        self._send(r.status, data, r.getheaders())

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = do_HEAD = handle_any


ThreadingHTTPServer(("0.0.0.0", LISTEN), H).serve_forever()
