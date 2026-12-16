#!/usr/bin/env python3
"""Transparent logger placed in front of the KOG's auth bridge, so each call can be tied to the pod that sent it.

The controllers call the bridge Service; the Service is pointed at this pod, which forwards every request
unchanged to the real bridge pod (TARGET) and prints `CALL <client ip> <method> <path> -> <status>`. A pod
talking to a ClusterIP Service keeps its own address, so the client ip is the controller pod's ip.
"""
import http.client, os, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOST, PORT = os.environ["TARGET"].rsplit(":", 1)
HOP = {"connection", "keep-alive", "transfer-encoding", "content-length", "proxy-connection", "host"}


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"

    def log_message(self, *a):
        pass

    def handle_any(self):
        t0 = time.time()
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n) if n else b""
        try:
            c = http.client.HTTPConnection(HOST, int(PORT), timeout=120)
            c.request(self.command, self.path, body, {k: v for k, v in self.headers.items() if k.lower() not in HOP})
            r = c.getresponse()
            data = r.read()
            status, hdrs = r.status, r.getheaders()
        except Exception as e:
            status, hdrs, data = 502, [], ('{"error":"attr-logger upstream: %s"}' % e).encode()
        print("CALL %.3f %.3f %s %s %s -> %s" % (t0, time.time(), self.client_address[0], self.command, self.path, status), flush=True)
        self.send_response(status)
        for k, v in hdrs:
            if k.lower() not in HOP:
                self.send_header(k, v)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = do_HEAD = handle_any


ThreadingHTTPServer(("0.0.0.0", 8080), H).serve_forever()
