#!/usr/bin/env python3
"""End-to-end tests: the real Roc binary against a fake Mattermost.

`roc test` can only run pure expects, so the Client state machine is tested
there with a simulator (src/ClientTest.roc). This harness covers the rest:
the actual sockets, HTTP calls, files, stdio framing and process behaviour.
The fake speaks just enough of Mattermost: the REST endpoints the server
calls, plus an RFC 6455 websocket that answers `ping` actions (or doesn't,
to simulate a half-dead connection).

Stdlib only. Usage: python3 tests/e2e.py [path/to/binary]
"""

import base64
import hashlib
import json
import os
import queue
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

BOT_ID = "bot-user"
TOKEN = "test-token-placeholder"
WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


def mk_post(pid, create_at, channel, user_id="user-id", message=None, ptype=""):
    return {
        "id": pid,
        "channel_id": channel,
        "user_id": user_id,
        "message": message if message is not None else f"msg {pid}",
        "create_at": create_at,
        "root_id": "",
        "type": ptype,
    }


class FakeMM:
    def __init__(self, channel):
        self.channel = channel
        self.lock = threading.Lock()
        self.posts = []  # channel history (server side)
        self.requests = []  # (method, path, auth, body)
        self.ws_connections = 0
        self.ws_frames = []  # parsed client frames
        self.pings = 0
        self.respond_to_pings = True
        self.sockets = []
        fake = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *args):
                pass

            def _body(self):
                n = int(self.headers.get("Content-Length") or 0)
                return self.rfile.read(n) if n else b""

            def _json(self, status, obj):
                data = json.dumps(obj).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def _record(self, body):
                with fake.lock:
                    fake.requests.append((self.command, self.path, self.headers.get("Authorization"), body))

            def do_GET(self):
                if self.path == "/api/v4/websocket":
                    return fake._websocket(self)
                self._record(None)
                if self.path == "/api/v4/users/me":
                    return self._json(200, {"id": BOT_ID})
                if self.path.startswith(f"/api/v4/channels/{fake.channel}/posts"):
                    with fake.lock:
                        ordered = sorted(fake.posts, key=lambda p: -p["create_at"])
                    return self._json(200, {"order": [p["id"] for p in ordered], "posts": {p["id"]: p for p in ordered}})
                if self.path == f"/api/v4/channels/{fake.channel}":
                    return self._json(200, {"id": fake.channel, "team_id": "team1"})
                return self._json(404, {"message": "not found"})

            def do_POST(self):
                raw = self._body()
                try:
                    body = json.loads(raw) if raw else None
                except ValueError:
                    body = raw
                self._record(body)
                if self.path == "/api/v4/posts":
                    if body.get("message") == "FAIL":
                        return self._json(500, {"message": "boom"})
                    return self._json(201, {"id": "new"})
                if self.path == "/api/v4/reactions":
                    return self._json(200, {})
                if self.path == "/api/v4/users/ids":
                    return self._json(200, [{"id": "user-id", "username": "alice"}, {"id": "u2", "username": "bob"}])
                if self.path == "/api/v4/teams/team1/posts/search":
                    hits = [mk_post("s1", 1751554800000, fake.channel, message="dentist on tuesday"),
                            mk_post("s2", 1751558400000, "other-channel", message="dentist elsewhere")]
                    return self._json(200, {"order": ["s2", "s1"], "posts": {p["id"]: p for p in hits}})
                if self.path.startswith("/api/v4/users/") and self.path.endswith("/typing"):
                    return self._json(200, {})
                return self._json(404, {"message": "not found"})

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        self.port = self.server.server_address[1]
        self.url = f"http://127.0.0.1:{self.port}"
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    # -- websocket ---------------------------------------------------------

    def _websocket(self, handler):
        key = handler.headers.get("Sec-WebSocket-Key", "")
        accept = base64.b64encode(hashlib.sha1((key + WS_GUID).encode()).digest()).decode()
        handler.wfile.write(
            ("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
             f"Sec-WebSocket-Accept: {accept}\r\n\r\n").encode())
        handler.wfile.flush()
        conn = handler.connection
        wlock = threading.Lock()
        entry = {"conn": conn, "wlock": wlock, "open": True}
        with self.lock:
            self.ws_connections += 1
            self.sockets.append(entry)
        rfile = handler.rfile
        try:
            while True:
                head = rfile.read(2)
                if len(head) < 2:
                    break
                op = head[0] & 0x0F
                masked = head[1] & 0x80
                n = head[1] & 0x7F
                if n == 126:
                    n = struct.unpack(">H", rfile.read(2))[0]
                elif n == 127:
                    n = struct.unpack(">Q", rfile.read(8))[0]
                mask = rfile.read(4) if masked else b"\0\0\0\0"
                payload = bytes(b ^ mask[i % 4] for i, b in enumerate(rfile.read(n)))
                if not masked:
                    raise RuntimeError("client frame was not masked")
                if op == 0x8:
                    break
                if op == 0x1:
                    frame = json.loads(payload)
                    with self.lock:
                        self.ws_frames.append(frame)
                    if frame.get("action") == "ping":
                        with self.lock:
                            self.pings += 1
                        if self.respond_to_pings:
                            self._send(entry, {"status": "OK", "data": {"text": "pong"}, "seq_reply": frame["seq"]})
        except (OSError, ValueError):
            pass
        finally:
            entry["open"] = False
            handler.close_connection = True

    def _send(self, entry, obj):
        data = json.dumps(obj).encode()
        n = len(data)
        head = bytes([0x81, n]) if n < 126 else bytes([0x81, 126]) + struct.pack(">H", n) if n < 65536 else bytes([0x81, 127]) + struct.pack(">Q", n)
        with entry["wlock"]:
            try:
                entry["conn"].sendall(head + data)
            except OSError:
                entry["open"] = False

    def send_posted(self, post, sender="alice"):
        frame = {"event": "posted", "broadcast": {"channel_id": post["channel_id"]},
                 "data": {"post": json.dumps(post), "sender_name": sender}}
        with self.lock:
            live = [s for s in self.sockets if s["open"]]
        for s in live:
            self._send(s, frame)
        return len(live)

    def open_sockets(self):
        with self.lock:
            return sum(1 for s in self.sockets if s["open"])

    def requests_to(self, method, path_prefix):
        with self.lock:
            return [r for r in self.requests if r[0] == method and r[1].startswith(path_prefix)]

    def stop(self):
        self.server.shutdown()
        with self.lock:
            for s in self.sockets:
                try:
                    s["conn"].shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass


class Server:
    """The binary under test, driven over stdio."""

    def __init__(self, binary, mm, state_dir, extra_env=None):
        env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "HOME": state_dir,
            "MATTERMOST_URL": mm.url,
            "MATTERMOST_BOT_TOKEN": TOKEN,
            "MATTERMOST_CHANNEL_ID": mm.channel,
            "MATTERMOST_STATE_DIR": state_dir,
        }
        env.update(extra_env or {})
        self.proc = subprocess.Popen([binary], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, env=env)
        self.out = queue.Queue()
        self.err_lines = []
        self.next_id = 1
        threading.Thread(target=self._pump, daemon=True).start()
        threading.Thread(target=self._pump_err, daemon=True).start()

    def _pump(self):
        for line in self.proc.stdout:
            self.out.put(json.loads(line))

    def _pump_err(self):
        for line in self.proc.stderr:
            self.err_lines.append(line.decode(errors="replace").rstrip())

    def send(self, obj):
        self.proc.stdin.write((json.dumps(obj) + "\n").encode())
        self.proc.stdin.flush()

    def request(self, method, params=None, timeout=10):
        rid = self.next_id
        self.next_id += 1
        msg = {"jsonrpc": "2.0", "id": rid, "method": method}
        if params is not None:
            msg["params"] = params
        self.send(msg)
        deadline = time.time() + timeout
        while time.time() < deadline:
            m = self.next_message(deadline - time.time())
            if m is not None and m.get("id") == rid:
                return m
        raise AssertionError(f"no response to {method}")

    def call(self, name, args=None):
        return self.request("tools/call", {"name": name, "arguments": args or {}})["result"]

    def next_message(self, timeout):
        try:
            return self.out.get(timeout=max(timeout, 0.01))
        except queue.Empty:
            return None

    def notifications(self, method, wait=1.5):
        got = []
        deadline = time.time() + wait
        while time.time() < deadline:
            m = self.next_message(deadline - time.time())
            if m is not None and m.get("method") == method:
                got.append(m["params"])
        return got

    def init(self):
        res = self.request("initialize", {"protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "e2e", "version": "0"}})
        self.send({"jsonrpc": "2.0", "method": "notifications/initialized"})
        return res

    def close(self):
        try:
            self.proc.stdin.close()
            return self.proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            return None


def wait_until(pred, timeout=5.0, step=0.05):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if pred():
            return True
        time.sleep(step)
    return pred()


# ---------------------------------------------------------------------------

BINARY = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "./mattermost-mcp-roc")
results = []
SCENARIOS = []


def scenario(fn):
    SCENARIOS.append(fn)
    return fn


def run_scenario(fn):
    channel = "ch" + uuid.uuid4().hex[:10]
    mm = FakeMM(channel)
    state = tempfile.mkdtemp(prefix="mm-e2e-")
    servers = []

    def start(extra_env=None, state_dir=None):
        s = Server(BINARY, mm, state_dir or state, extra_env)
        servers.append(s)
        return s

    t0 = time.time()
    try:
        fn(mm, state, start)
        results.append((fn.__name__, True, ""))
        print(f"  ✓ {fn.__name__} ({time.time() - t0:.1f}s)")
    except Exception as e:  # noqa: BLE001
        stderr = "\n".join(l for s in servers for l in s.err_lines[-8:])
        results.append((fn.__name__, False, f"{type(e).__name__}: {e}"))
        print(f"  ✗ {fn.__name__}: {type(e).__name__}: {e}\n    stderr tail:\n      " + stderr.replace("\n", "\n      "))
    finally:
        for s in servers:
            s.close()
        mm.stop()
        shutil.rmtree(state, ignore_errors=True)
        shutil.rmtree(f"/tmp/mm-channel-dedup-{channel}", ignore_errors=True)


def connected(mm):
    return wait_until(lambda: mm.open_sockets() >= 1 and any(f.get("action") == "authentication_challenge" for f in mm.ws_frames))


@scenario
def mcp_handshake_and_tool_catalogue(mm, state, start):
    s = start()
    res = s.init()["result"]
    assert res["protocolVersion"] == "2025-03-26", res
    assert res["serverInfo"] == {"name": "mattermost", "version": "0.1.0"}, res
    assert res["capabilities"] == {"tools": {}, "experimental": {"claude/channel": {}, "claude/channel/permission": {}}}, res
    assert "stay silent" in res["instructions"]
    tools = s.request("tools/list")["result"]["tools"]
    assert [t["name"] for t in tools] == ["reply", "post", "react", "history", "search"]
    assert tools[0]["inputSchema"]["required"] == ["channel_id", "text"]
    assert "required" not in tools[3]["inputSchema"]
    assert s.request("ping")["result"] == {}
    assert s.request("resources/list")["error"]["code"] == -32601
    err = s.request("tools/call", {"name": "nope", "arguments": {}})["error"]
    assert err["code"] == -32603 and "unknown tool: nope" in err["message"], err
    # stdin EOF ends the process cleanly
    assert s.close() == 0


@scenario
def websocket_authenticates_with_seq_and_token(mm, state, start):
    s = start()
    s.init()
    assert connected(mm)
    auth = next(f for f in mm.ws_frames if f.get("action") == "authentication_challenge")
    assert auth == {"seq": 1, "action": "authentication_challenge", "data": {"token": TOKEN}}, auth
    me = mm.requests_to("GET", "/api/v4/users/me")[0]
    assert me[2] == f"Bearer {TOKEN}", me


@scenario
def reply_post_react_hit_rest_with_auth(mm, state, start):
    s = start()
    s.init()
    r = s.call("reply", {"channel_id": "c-other", "text": "hello"})
    assert r == {"content": [{"type": "text", "text": "sent"}], "isError": False}, r
    r = s.call("post", {"text": "proactive"})
    assert r["content"][0]["text"] == f"sent to {mm.channel}" and r["isError"] is False, r
    r = s.call("react", {"post_id": "p1", "emoji": ":bookmark:"})
    assert r["content"][0]["text"] == "reacted", r
    posts = mm.requests_to("POST", "/api/v4/posts")
    assert [p[3] for p in posts] == [{"channel_id": "c-other", "message": "hello"}, {"channel_id": mm.channel, "message": "proactive"}], posts
    assert all(p[2] == f"Bearer {TOKEN}" for p in posts)
    react = mm.requests_to("POST", "/api/v4/reactions")[0][3]
    assert react == {"user_id": BOT_ID, "post_id": "p1", "emoji_name": "bookmark"}, react


@scenario
def empty_text_and_rest_failures_are_tool_errors(mm, state, start):
    s = start()
    s.init()
    r = s.call("reply", {"channel_id": "c", "text": "  \n "})
    assert r["isError"] is True and r["content"][0]["text"] == \
        "error: reply text is empty. Do not call the reply tool with empty text — stay silent instead.", r
    r = s.call("post", {"text": ""})
    assert r["isError"] is True and "post text is empty" in r["content"][0]["text"], r
    assert mm.requests_to("POST", "/api/v4/posts") == []
    r = s.call("post", {"text": "FAIL"})
    assert r["isError"] is True and r["content"][0]["text"].startswith("error: Failed to post message: 500"), r
    r = s.call("react", {"post_id": "p1"})
    assert r["isError"] is True and "requires both post_id and emoji" in r["content"][0]["text"], r
    r = s.call("search", {"query": "  "})
    assert r["isError"] is True and "non-empty query" in r["content"][0]["text"], r


@scenario
def history_and_search_format_transcripts(mm, state, start):
    mm.posts = [mk_post("a", 1751554800000, mm.channel, message="the earlier one\n\n  continued"),
                mk_post("b", 1751558400000, mm.channel, user_id="u2", message="the later one"),
                mk_post("c", 1751562000000, mm.channel, user_id="zzzzzzzzzzzz", message="")]
    s = start()
    s.init()
    text = s.call("history", {"limit": 500})["content"][0]["text"]
    assert text == ("[2025-07-03 15:00] alice: the earlier one continued\n"
                    "[2025-07-03 16:00] bob: the later one\n"
                    "[2025-07-03 17:00] user:zzzzzzzz: (no text / attachment)"), text
    hist = mm.requests_to("GET", f"/api/v4/channels/{mm.channel}/posts")
    assert hist[-1][1].endswith("per_page=200"), hist
    text = s.call("search", {"query": " dentist "})["content"][0]["text"]
    assert text == '1 match(es) for "dentist":\n[2025-07-03 15:00] alice: dentist on tuesday', text
    search = mm.requests_to("POST", "/api/v4/teams/team1/posts/search")[0][3]
    assert search == {"terms": "dentist", "is_or_search": False}, search
    s.call("search", {"query": "again"})
    assert len(mm.requests_to("GET", f"/api/v4/channels/{mm.channel}")) - len(hist) == 1  # team id cached


@scenario
def inbound_post_becomes_channel_notification(mm, state, start):
    s = start()
    s.init()
    assert connected(mm)
    time.sleep(0.2)
    mm.send_posted(mk_post("live1", 1751554800000, mm.channel, message="hi agent"))
    mm.send_posted(mk_post("echo", 1751554800001, mm.channel, user_id=BOT_ID))  # bot echo: filtered
    mm.send_posted(mk_post("other", 1751554800002, "other-channel"))  # other channel: ignored
    got = s.notifications("notifications/claude/channel")
    assert got == [{"content": "hi agent", "meta": {"channel_id": mm.channel, "post_id": "live1", "user_id": "user-id",
                                                    "username": "alice", "ts": "2025-07-03T15:00:00.000Z"}}], got
    # the position was persisted
    with open(f"{state}/last-seen-{mm.channel}.json") as f:
        assert json.load(f) == {"create_at": 1751554800000, "post_id": "live1"}
    # typing indicator started
    assert wait_until(lambda: len(mm.requests_to("POST", f"/api/v4/users/{BOT_ID}/typing")) >= 1)
    assert mm.requests_to("POST", f"/api/v4/users/{BOT_ID}/typing")[0][3] == {"channel_id": mm.channel}


@scenario
def system_events_dropped_unless_allowed(mm, state, start):
    s = start()
    s.init()
    assert connected(mm)
    time.sleep(0.2)
    mm.send_posted(mk_post("j1", 1000, mm.channel, ptype="system_join_channel", message="alice joined"))
    mm.send_posted(mk_post("m1", 2000, mm.channel, message="real"))
    got = s.notifications("notifications/claude/channel")
    assert [g["meta"]["post_id"] for g in got] == ["m1"], got


@scenario
def system_events_forwarded_with_allowlist(mm, state, start):
    s = start({"MATTERMOST_ALLOW_SYSTEM_EVENTS": "system_join_channel"})
    s.init()
    assert connected(mm)
    time.sleep(0.2)
    mm.send_posted(mk_post("j1", 1000, mm.channel, ptype="system_join_channel"))
    mm.send_posted(mk_post("l1", 2000, mm.channel, ptype="system_leave_channel"))
    got = s.notifications("notifications/claude/channel")
    assert [g["meta"]["post_id"] for g in got] == ["j1"], got


@scenario
def inbound_prefix_and_allowlist_gating(mm, state, start):
    with open(f"{state}/access.json", "w") as f:
        json.dump({"allowFrom": ["user-id"], "policy": "allowlist"}, f)
    s = start({"MATTERMOST_INBOUND_PREFIX": "  Run the memo spec.  "})
    s.init()
    assert connected(mm)
    time.sleep(0.2)
    mm.send_posted(mk_post("stranger", 1000, mm.channel, user_id="u2", message="let me in"))
    mm.send_posted(mk_post("ok", 2000, mm.channel, message="the memo"))
    got = s.notifications("notifications/claude/channel")
    assert [g["content"] for g in got] == ["Run the memo spec.\n\nthe memo"], got


@scenario
def permission_relay_round_trip(mm, state, start):
    s = start()
    s.init()
    assert connected(mm)
    s.send({"jsonrpc": "2.0", "method": "notifications/claude/channel/permission_request",
            "params": {"request_id": "abcde", "tool_name": "Bash", "description": "list files", "input_preview": "ls"}})
    assert wait_until(lambda: len(mm.requests_to("POST", "/api/v4/posts")) == 1)
    prompt = mm.requests_to("POST", "/api/v4/posts")[0][3]
    assert prompt == {"channel_id": mm.channel, "message": "🔒 Claude wants to run **Bash**: list files\n\nReply `yes abcde` or `no abcde`"}, prompt
    time.sleep(0.2)
    mm.send_posted(mk_post("v1", 1000, mm.channel, message="  YES abcde "))
    mm.send_posted(mk_post("v2", 2000, mm.channel, message="n qwert"))
    mm.send_posted(mk_post("v3", 3000, mm.channel, message="yes hello"))  # 'l' not in the id alphabet: chat
    deadline = time.time() + 2
    perms, chat = [], []
    while time.time() < deadline:
        m = s.next_message(deadline - time.time())
        if m and m.get("method") == "notifications/claude/channel/permission":
            perms.append(m["params"])
        elif m and m.get("method") == "notifications/claude/channel":
            chat.append(m["params"]["content"])
    assert perms == [{"request_id": "abcde", "behavior": "allow"}, {"request_id": "qwert", "behavior": "deny"}], perms
    assert chat == ["yes hello"], chat


@scenario
def first_connect_records_position_without_replay(mm, state, start):
    mm.posts = [mk_post("p0", 100, mm.channel), mk_post("p1", 200, mm.channel)]
    s = start()
    s.init()
    assert connected(mm)
    assert s.notifications("notifications/claude/channel", wait=1.0) == []
    with open(f"{state}/last-seen-{mm.channel}.json") as f:
        assert json.load(f)["post_id"] == "p1"


@scenario
def backfill_replays_missed_posts_oldest_first(mm, state, start):
    mm.posts = [mk_post("p0", 100, mm.channel), mk_post("own", 150, mm.channel, user_id=BOT_ID),
                mk_post("p2", 300, mm.channel), mk_post("p1", 200, mm.channel)]
    with open(f"{state}/last-seen-{mm.channel}.json", "w") as f:
        json.dump({"create_at": 100, "post_id": "p0"}, f)
    s = start()
    s.init()
    got = s.notifications("notifications/claude/channel", wait=2.0)
    assert [g["meta"]["post_id"] for g in got] == ["p1", "p2"], got
    assert got[0]["meta"]["username"] == "alice"
    with open(f"{state}/last-seen-{mm.channel}.json") as f:
        assert json.load(f)["post_id"] == "p2"


@scenario
def post_both_live_and_backfilled_is_delivered_once(mm, state, start):
    p1 = mk_post("p1", 200, mm.channel)
    mm.posts = [mk_post("p0", 100, mm.channel), p1]
    with open(f"{state}/last-seen-{mm.channel}.json", "w") as f:
        json.dump({"create_at": 100, "post_id": "p0"}, f)
    s = start()
    s.init()
    assert wait_until(lambda: mm.open_sockets() >= 1, step=0.005)
    mm.send_posted(p1)  # races the backfill fetch
    got = s.notifications("notifications/claude/channel", wait=1.5)
    assert [g["meta"]["post_id"] for g in got] == ["p1"], got


@scenario
def keepalive_pings_on_interval(mm, state, start):
    s = start({"MATTERMOST_PING_INTERVAL_MS": "200"})
    s.init()
    assert connected(mm)
    time.sleep(1.1)
    with mm.lock:
        pings = [f for f in mm.ws_frames if f.get("action") == "ping"]
    assert len(pings) >= 3, len(pings)
    seqs = [f["seq"] for f in pings]
    assert seqs == sorted(seqs) and seqs[0] == 2, seqs  # seq 1 was the auth challenge
    assert mm.ws_connections == 1


@scenario
def half_dead_socket_is_torn_down_and_reconnected_with_backfill(mm, state, start):
    with open(f"{state}/last-seen-{mm.channel}.json", "w") as f:
        json.dump({"create_at": 100, "post_id": "p0"}, f)
    mm.posts = [mk_post("p0", 100, mm.channel)]
    mm.respond_to_pings = False  # socket stays open, server never answers
    s = start({"MATTERMOST_PING_INTERVAL_MS": "200"})
    s.init()
    assert connected(mm)
    # a post lands while the client is deaf; backfill after reconnect must deliver it
    mm.posts.append(mk_post("missed", 200, mm.channel))
    assert wait_until(lambda: mm.ws_connections >= 2, timeout=4), mm.ws_connections
    got = s.notifications("notifications/claude/channel", wait=1.0)
    assert [g["meta"]["post_id"] for g in got] == ["missed"], got
    assert any("ping unanswered; forcing reconnect" in l for l in s.err_lines), s.err_lines


@scenario
def server_close_triggers_reconnect_with_backoff(mm, state, start):
    s = start()
    s.init()
    assert connected(mm)
    t_drop = time.time()
    with mm.lock:
        for sock in mm.sockets:
            sock["conn"].shutdown(socket.SHUT_RDWR)
    assert wait_until(lambda: mm.ws_connections >= 2, timeout=4)
    elapsed = time.time() - t_drop
    assert 0.9 <= elapsed <= 2.5, elapsed  # first reconnect delay is 1s
    assert sum("Disconnected, will reconnect" in l for l in s.err_lines) == 1, s.err_lines


@scenario
def two_processes_deliver_each_post_once(mm, state, start):
    state_b = tempfile.mkdtemp(prefix="mm-e2e-b-")
    try:
        a = start()
        b = start(state_dir=state_b)
        a.init()
        b.init()
        assert wait_until(lambda: mm.open_sockets() >= 2)
        time.sleep(0.3)
        for i in range(5):
            mm.send_posted(mk_post(f"x{i}", 1000 + i, mm.channel))
        got_a = a.notifications("notifications/claude/channel", wait=1.5)
        got_b = b.notifications("notifications/claude/channel", wait=0.2)
        ids = sorted(g["meta"]["post_id"] for g in got_a + got_b)
        assert ids == [f"x{i}" for i in range(5)], (got_a, got_b)
        assert len(os.listdir(f"/tmp/mm-channel-dedup-{mm.channel}")) == 5
    finally:
        shutil.rmtree(state_b, ignore_errors=True)


@scenario
def typing_repeats_every_4s_until_a_reply(mm, state, start):
    s = start()
    s.init()
    assert connected(mm)
    time.sleep(0.2)
    typing = lambda: len(mm.requests_to("POST", f"/api/v4/users/{BOT_ID}/typing"))
    mm.send_posted(mk_post("t1", 1000, mm.channel))
    assert wait_until(lambda: typing() == 1, timeout=2)
    assert wait_until(lambda: typing() == 2, timeout=5), typing()  # re-sent after ~4s
    s.call("reply", {"channel_id": mm.channel, "text": "done"})
    n = typing()
    time.sleep(4.5)
    assert typing() == n, (n, typing())  # cleared by the reply


@scenario
def dedup_dir_is_pruned_to_500_newest(mm, state, start):
    d = f"/tmp/mm-channel-dedup-{mm.channel}"
    os.makedirs(d, exist_ok=True)
    old = time.time() - 3600
    for i in range(600):
        p = f"{d}/old{i:03d}"
        open(p, "w").close()
        os.utime(p, (old + i, old + i))
    s = start()
    s.init()
    assert connected(mm)
    time.sleep(0.2)
    mm.send_posted(mk_post("fresh", 1000, mm.channel))
    assert len(s.notifications("notifications/claude/channel", wait=1.0)) == 1
    names = set(os.listdir(d))
    assert len(names) == 500 and "fresh" in names and "old000" not in names and "old599" in names, len(names)


@scenario
def dotenv_in_state_dir_supplies_config(mm, state, start):
    with open(f"{state}/.env", "w") as f:
        f.write(f"MATTERMOST_URL={mm.url}\nMATTERMOST_BOT_TOKEN={TOKEN}\nMATTERMOST_CHANNEL_ID={mm.channel}\n")
    env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": state, "MATTERMOST_STATE_DIR": state}
    proc = subprocess.Popen([BINARY], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
    proc.stdin.write(b'{"jsonrpc":"2.0","id":1,"method":"ping"}\n')
    proc.stdin.flush()
    line = proc.stdout.readline()
    proc.stdin.close()
    proc.wait(timeout=5)
    assert json.loads(line) == {"jsonrpc": "2.0", "id": 1, "result": {}}, line


@scenario
def missing_config_exits_1(mm, state, start):
    env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": state}
    r = subprocess.run([BINARY], env=env, capture_output=True, timeout=10)
    assert r.returncode == 1, r
    assert b"Missing required config" in r.stderr and r.stdout == b"", r


if __name__ == "__main__":
    for fn in SCENARIOS:
        run_scenario(fn)
    print(f"\n{sum(ok for _, ok, _ in results)} passed, {sum(not ok for _, ok, _ in results)} failed")
    sys.exit(0 if all(ok for _, ok, _ in results) else 1)
