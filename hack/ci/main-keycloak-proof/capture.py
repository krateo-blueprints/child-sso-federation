# Collects the logout tokens Keycloak POSTs to a client's back-channel URL, for the proof to replay elsewhere.
import http.server, json, urllib.parse
T = []


class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0))
        T.extend(urllib.parse.parse_qs(self.rfile.read(n).decode()).get("logout_token", []))
        self.send_response(200)
        self.end_headers()

    def do_GET(self):
        b = json.dumps(T).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def log_message(self, *a):
        pass


http.server.HTTPServer(("0.0.0.0", 9090), H).serve_forever()
