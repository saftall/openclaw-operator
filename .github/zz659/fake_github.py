"""Stand-in for api.github.com, fork evidence only.

usage: fake_github.py CERT KEY ROOT REFUSALS LOG
Refuses the first REFUSALS requests with 403 (-1: all of them), each with a new
request ID, then serves files of the repository at ROOT.
"""
import base64, http.server, json, os, ssl, sys, threading, time

cert, key, root, refusals, log = sys.argv[1:]
refusals = int(refusals)
lock, count = threading.Lock(), 0


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        global count
        with lock:
            count += 1
            n = count
        path = self.path.split("?")[0]
        parts = path.strip("/").split("/", 4)  # repos/OWNER/REPO/contents/PATH
        status, body = 404, {"message": "Not Found"}
        if refusals < 0 or n <= refusals:
            status, body = 403, {"message": "API rate limit exceeded for 192.0.2.1."}
        elif len(parts) == 5 and parts[3] == "contents":
            file = os.path.join(root, parts[4])
            if os.path.isfile(file):
                with open(file, "rb") as f:
                    status, body = 200, {"encoding": "base64", "content": base64.b64encode(f.read()).decode()}
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("X-GitHub-Request-Id", f"FAKE:{n}")
        if status == 403:
            for name, value in (("Limit", "60"), ("Remaining", "0"), ("Reset", str(int(time.time()) // 3600 * 3600 + 3600)), ("Resource", "core")):
                self.send_header("X-RateLimit-" + name, value)
        self.end_headers()
        self.wfile.write(data)
        with lock, open(log, "a") as f:
            f.write(f"{time.strftime('%H:%M:%S')} {status} auth={'yes' if self.headers.get('Authorization') else 'no'} {self.path}\n")

    def log_message(self, *args):
        pass


server = http.server.ThreadingHTTPServer(("0.0.0.0", 443), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(cert, key)
server.socket = context.wrap_socket(server.socket, server_side=True)
server.serve_forever()
