#!/usr/bin/env -S python3 -I
"""Fake `tailscaled` for tests/e2e_tsnet.py. Stdlib only.

Serves just enough LocalAPI over the --socket Unix socket: /status and
/whois?addr=<ip>. WhoIs answers come from <statedir>/fake-whois.json
({ip: WhoIsResponse}), re-read on every request so a test can swap the
device behind an address mid-run. Records its argv and environment in
<statedir>/fake-tailscaled.json and writes <statedir>/fake-tailscaled.term
when it receives SIGTERM.
"""

import json
import os
import signal
import socket
import sys
import threading
import urllib.parse


def flag(name):
    for a in sys.argv[1:]:
        if a.startswith(f"--{name}="):
            return a.split("=", 1)[1]
    return None


statedir = flag("statedir")
sock_path = flag("socket")
# the environment as exec'd (os.environ may gain LC_CTYPE from Python itself)
with open("/proc/self/environ", "rb") as f:
    exec_env = dict(kv.decode().split("=", 1) for kv in f.read().split(b"\0") if kv)
with open(os.path.join(statedir, "fake-tailscaled.json"), "w") as f:
    json.dump({"argv": sys.argv[1:], "env": exec_env}, f)


def on_term(*_):
    open(os.path.join(statedir, "fake-tailscaled.term"), "w").close()
    os._exit(0)


signal.signal(signal.SIGTERM, on_term)


def respond(conn, status, body):
    head = f"HTTP/1.1 {status} X\r\nContent-Type: application/json\r\n"
    data = body.encode()
    # exercise both framings the client must handle
    if len(data) % 2:
        conn.sendall((head + "Transfer-Encoding: chunked\r\n\r\n").encode() + f"{len(data):x}\r\n".encode() + data + b"\r\n0\r\n\r\n")
    else:
        conn.sendall((head + f"Content-Length: {len(data)}\r\n\r\n").encode() + data)


def handle(conn):
    try:
        buf = b""
        while b"\r\n\r\n" not in buf:
            chunk = conn.recv(4096)
            if not chunk:
                return
            buf += chunk
        line = buf.split(b"\r\n", 1)[0].decode()
        _, target, _ = line.split(" ", 2)
        url = urllib.parse.urlparse(target)
        if url.path == "/localapi/v0/status":
            respond(conn, 200, json.dumps({"BackendState": "Running", "Peer": {}}))
        elif url.path == "/localapi/v0/serve-config":
            # a fresh node has none: `null`, as real tailscaled 1.104.5 answers
            try:
                with open(os.path.join(statedir, "fake-serve-config.json")) as f:
                    respond(conn, 200, f.read())
            except FileNotFoundError:
                respond(conn, 200, "null")
        elif url.path == "/localapi/v0/whois":
            addr = urllib.parse.parse_qs(url.query).get("addr", [""])[0]
            try:
                with open(os.path.join(statedir, "fake-whois.json")) as f:
                    table = json.load(f)
            except FileNotFoundError:
                table = {}
            with open(os.path.join(statedir, "fake-whois.log"), "a") as f:
                f.write(target + "\n")
            if addr in table:
                body = table[addr] if isinstance(table[addr], str) else json.dumps(table[addr])
                respond(conn, 200, body)
            else:
                respond(conn, 404, '"no match for IP:port"')
        else:
            respond(conn, 404, '"not found"')
    finally:
        conn.close()


srv = socket.socket(socket.AF_UNIX)
if os.path.exists(sock_path):
    os.unlink(sock_path)
srv.bind(sock_path)
srv.listen(16)
while True:
    c, _ = srv.accept()
    threading.Thread(target=handle, args=(c,), daemon=True).start()
