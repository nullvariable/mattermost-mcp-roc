#!/usr/bin/env python3
"""End-to-end tests for the optional Tailscale identity feature (MATTERMOST_TSNET_*).

The real binary runs against the fake Mattermost from e2e.py plus fake
`tailscaled` / `tailscale` executables (tests/fake_tailscaled.py,
tests/fake_tailscale.py) placed first on PATH. No tailnet, no real keys:
the auth key is tskey-auth-PLACEHOLDER. The fakes stand in for Serve, so the
test talks to the loopback backend directly and supplies X-Forwarded-For
the way Serve would.

Stdlib only. Usage: python3 tests/e2e_tsnet.py [path/to/binary] [baseline-binary]
The optional baseline is a build without this feature; with it, the stdio
initialize/tools output is compared byte for byte (TSNET unset).
"""

import http.client
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import uuid

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import e2e  # noqa: E402  (the fake Mattermost and stdio driver)

BINARY = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "./mattermost-mcp-roc")
BASELINE = os.path.abspath(sys.argv[2]) if len(sys.argv) > 2 else None
KEY = "tskey-auth-PLACEHOLDER"
ACCEPT = "application/json, text/event-stream"
AGENT_IP, WORKSTATION_IP, OTHER_IP = "100.64.0.20", "fd7a:115c:a1e0::21", "100.64.0.22"


def identity(stable_id, host, tags=None, login=None):
    node = {"StableID": stable_id, "Hostinfo": {"Hostname": host}}
    if tags is not None:
        node["Tags"] = tags
    out = {"Node": node}
    if login:
        out["UserProfile"] = {"LoginName": login}
    return out


WHOIS = {
    AGENT_IP: identity("node-agent", "agent-box", tags=["tag:agents"]),
    WORKSTATION_IP: identity("node-ws", "Workstation", login="dev@example.invalid"),
    OTHER_IP: identity("node-other", "other-box", tags=["tag:other"]),
    "100.64.0.23": "{not json",
}


def fake_bin():
    d = tempfile.mkdtemp(prefix="fake-ts-bin-")
    for name, src in (("tailscaled", "fake_tailscaled.py"), ("tailscale", "fake_tailscale.py")):
        shutil.copy(os.path.join(HERE, src), os.path.join(d, name))
        os.chmod(os.path.join(d, name), 0o755)
    return d


class Run:
    """One server process with TSNET configured, plus its scratch dirs."""

    def __init__(self, tsnet_env, whois=None, prepare=None):
        self.channel = "ch" + uuid.uuid4().hex[:10]
        self.mm = e2e.FakeMM(self.channel)
        self.state = tempfile.mkdtemp(prefix="mm-e2e-ts-")
        self.ts_dir = os.path.join(self.state, "tsnet")
        os.makedirs(self.ts_dir)
        with open(os.path.join(self.ts_dir, "fake-whois.json"), "w") as f:
            json.dump(whois if whois is not None else WHOIS, f)
        if prepare:
            prepare(self.ts_dir)
        self.bin = fake_bin()
        env = {"PATH": self.bin + ":" + os.environ.get("PATH", "/usr/bin:/bin")}
        env.update(tsnet_env)
        self.server = e2e.Server(BINARY, self.mm, self.state, env)

    def cli_calls(self):
        try:
            with open(os.path.join(self.ts_dir, "fake-cli.jsonl")) as f:
                return [json.loads(l) for l in f]
        except FileNotFoundError:
            return []

    def daemon(self):
        with open(os.path.join(self.ts_dir, "fake-tailscaled.json")) as f:
            return json.load(f)

    def backend_port(self):
        assert e2e.wait_until(lambda: any(c["args"][:2] == ["serve", "--bg"] for c in self.cli_calls()), timeout=10), self.cli_calls()
        serve = next(c for c in self.cli_calls() if c["args"][:2] == ["serve", "--bg"])
        return int(serve["args"][3].rsplit(":", 1)[1])

    def set_whois(self, table):
        with open(os.path.join(self.ts_dir, "fake-whois.json"), "w") as f:
            json.dump(table, f)

    def stderr(self):
        return "\n".join(self.server.err_lines)

    def stop(self):
        p = self.server.proc
        if p.poll() is None:
            p.send_signal(signal.SIGTERM)
            try:
                p.wait(timeout=10)
            except subprocess.TimeoutExpired:
                p.kill()
        self.mm.stop()
        shutil.rmtree(self.state, ignore_errors=True)
        shutil.rmtree(self.bin, ignore_errors=True)
        shutil.rmtree(f"/tmp/mm-channel-dedup-{self.channel}", ignore_errors=True)


def req(port, method, body=None, headers=None, path="/mcp"):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    h = {"Content-Type": "application/json", "Accept": ACCEPT}
    h.update(headers or {})
    conn.request(method, path, body=json.dumps(body) if isinstance(body, dict) else body, headers=h)
    r = conn.getresponse()
    data = r.read().decode()
    conn.close()
    return r.status, dict((k.lower(), v) for k, v in r.getheaders()), data


INIT = {"jsonrpc": "2.0", "id": 1, "method": "initialize",
        "params": {"protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "remote", "version": "0"}}}
LIST = {"jsonrpc": "2.0", "id": 2, "method": "tools/list"}

base_env = {"MATTERMOST_TSNET_AUTHKEY": KEY, "MATTERMOST_TSNET_LISTEN": ":8443",
            "MATTERMOST_TSNET_ALLOW": "tag:agents, device:workstation"}

results = []
SCENARIOS = []


def scenario(fn):
    SCENARIOS.append(fn)
    return fn


def run_scenario(fn):
    t0 = time.monotonic()
    runs = []
    try:
        fn(runs)
        results.append((fn.__name__, True))
        print(f"  ✓ {fn.__name__} ({time.monotonic() - t0:.1f}s)")
    except Exception as e:  # noqa: BLE001
        results.append((fn.__name__, False))
        tail = "\n".join(l for r in runs for l in r.server.err_lines[-10:])
        print(f"  ✗ {fn.__name__}: {type(e).__name__}: {e}\n    stderr tail:\n      " + tail.replace("\n", "\n      "))
    finally:
        for r in runs:
            r.stop()


def start(runs, env, **kw):
    r = Run(env, **kw)
    runs.append(r)
    return r


def exited(r, timeout=10):
    try:
        return r.server.proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        return None


# ---------------------------------------------------------------------------


@scenario
def config_errors_fail_fast_without_echoing_the_key(runs):
    bad = [
        {**base_env, "MATTERMOST_TSNET_ALLOW": ""},                       # explicitly empty
        {**base_env, "MATTERMOST_TSNET_HOSTNAME": "   "},                 # whitespace = empty
        {**base_env, "MATTERMOST_TSNET_TYPO": KEY},                       # unknown name
        {k: v for k, v in base_env.items() if k != "MATTERMOST_TSNET_ALLOW"},  # LISTEN needs ALLOW
        {**base_env, "MATTERMOST_TSNET_ALLOW": "tag:agents,"},            # empty rule
        {**base_env, "MATTERMOST_TSNET_LISTEN": "0.0.0.0:8443"},
        {"MATTERMOST_TSNET_AUTHKEY": KEY},                                # no half enabled
        {**base_env, "MATTERMOST_TSNET_AUTHKEY": "PLACEHOLDER-not-a-tskey"},
    ]
    for env in bad:
        r = start(runs, env)
        assert exited(r) == 1, env
        assert e2e.wait_until(lambda: r.server.err_lines, timeout=2)
        assert "PLACEHOLDER" not in r.stderr(), r.stderr()
        assert "MATTERMOST_TSNET" in r.stderr(), r.stderr()
        assert not os.path.exists(os.path.join(r.ts_dir, "fake-tailscaled.json")), "no child for invalid config"


@scenario
def tsnet_in_state_dir_dotenv_is_validated_too(runs):
    r = Run.__new__(Run)
    # build by hand: the .env lives in the state dir before start
    r.channel = "ch" + uuid.uuid4().hex[:10]
    r.mm = e2e.FakeMM(r.channel)
    r.state = tempfile.mkdtemp(prefix="mm-e2e-ts-")
    r.ts_dir = os.path.join(r.state, "tsnet")
    r.bin = fake_bin()
    with open(os.path.join(r.state, ".env"), "w") as f:
        f.write("MATTERMOST_TSNET_LISTEN=\n")
    r.server = e2e.Server(BINARY, r.mm, r.state, {"PATH": r.bin + ":" + os.environ["PATH"]})
    runs.append(r)
    assert exited(r) == 1
    assert e2e.wait_until(lambda: "MATTERMOST_TSNET_LISTEN must not be empty" in r.stderr(), timeout=2), r.stderr()


@scenario
def service_auth_is_rejected_on_this_platform(runs):
    for env in (
        {"MATTERMOST_TSNET_AUTHKEY": KEY, "MATTERMOST_TSNET_EXPECT_MM_DEVICE": "mm-device"},
        {**base_env, "MATTERMOST_TSNET_EXPECT_MM_DEVICE": "mm-device"},
    ):
        r = start(runs, env)
        assert exited(r) == 1
        assert e2e.wait_until(lambda: "not supported on this platform" in r.stderr(), timeout=2), r.stderr()
        assert "PLACEHOLDER" not in r.stderr()
        assert not os.path.exists(os.path.join(r.ts_dir, "fake-tailscaled.json")), "rejected before any child starts"
    # validation still runs first: an invalid device name is a config error
    r = start(runs, {"MATTERMOST_TSNET_AUTHKEY": KEY, "MATTERMOST_TSNET_EXPECT_MM_DEVICE": "mm_device"})
    assert exited(r) == 1
    assert e2e.wait_until(lambda: "Invalid MATTERMOST_TSNET_EXPECT_MM_DEVICE" in r.stderr(), timeout=2), r.stderr()


@scenario
def node_lifecycle_child_flags_env_and_key_handling(runs):
    r = start(runs, {**base_env, "MATTERMOST_TSNET_HOSTNAME": "bridge", "MATTERMOST_TSNET_CONTROL_URL": "http://127.0.0.1:9"})
    port = r.backend_port()
    ts = os.path.realpath(r.ts_dir)
    d = r.daemon()
    assert d["argv"] == ["--tun=userspace-networking", f"--state={ts}/tailscaled.state", f"--statedir={ts}",
                         f"--socket={ts}/tailscaled.sock", "--port=0", "--no-logs-no-support"], d["argv"]
    assert sorted(d["env"]) == ["HOME", "PATH", "XDG_CACHE_HOME"], sorted(d["env"])  # no Mattermost credentials
    assert d["env"]["HOME"] == ts and d["env"]["XDG_CACHE_HOME"] == ts
    calls = r.cli_calls()
    assert [c["args"][0] for c in calls] == ["serve", "up", "serve"], calls
    assert calls[0]["args"] == ["serve", "reset"], calls[0]
    up = calls[1]
    assert up["key_ok"] and up["key_mode"] == "0o600" and up["key_dir_mode"] == "0o700", up
    assert up["args"][2:] == ["--hostname=bridge", "--accept-dns=false", "--timeout=30s", "--login-server=http://127.0.0.1:9"], up
    assert up["args"][1].startswith(f"--auth-key=file:{ts}/join-"), up
    assert not os.path.exists(up["key_file"]) and not os.path.exists(os.path.dirname(up["key_file"])), "key dir removed after up"
    assert calls[2]["args"] == ["serve", "--bg", "--https=8443", f"http://127.0.0.1:{port}"], calls[2]
    assert all(KEY not in json.dumps(c["args"]) for c in calls), "key never in argv"
    assert oct(os.stat(ts).st_mode & 0o777) == "0o700"
    assert os.path.isdir(os.path.join(ts, "owner.lock"))
    assert "PLACEHOLDER" not in r.stderr()
    # clean stop: SIGTERM reaches the child, the lock is released
    r.server.proc.send_signal(signal.SIGTERM)
    assert exited(r) == 0, r.stderr()
    assert os.path.exists(os.path.join(ts, "fake-tailscaled.term")), "child got SIGTERM"
    assert not os.path.exists(os.path.join(ts, "owner.lock"))


@scenario
def remote_requests_are_authenticated_every_time(runs):
    r = start(runs, base_env)
    port = r.backend_port()
    r.server.init()
    assert e2e.connected(r.mm)
    # missing, listed, hostname and unknown/malformed sources are denied, even before routing
    for headers in ({}, {"X-Forwarded-For": f"{AGENT_IP}, {OTHER_IP}"}, {"X-Forwarded-For": "agent-box"},
                    {"X-Forwarded-For": "100.64.0.99"}, {"X-Forwarded-For": "100.64.0.23"},
                    {"X-Forwarded-For": OTHER_IP}):
        status, _, body = req(port, "POST", INIT, headers)
        assert status == 403 and "instructions" not in body, (headers, status, body)
    assert req(port, "POST", INIT, {"X-Forwarded-For": OTHER_IP}, path="/elsewhere")[0] == 403
    agent = {"X-Forwarded-For": AGENT_IP}
    assert req(port, "POST", INIT, agent, path="/elsewhere")[0] == 404
    assert req(port, "POST", INIT, {**agent, "Origin": "https://evil.example.invalid"})[0] == 403
    assert req(port, "POST", LIST, agent)[0] == 400  # no session
    status, h, body = req(port, "POST", INIT, agent)
    assert status == 200, (status, body)
    assert "Messages arrive from Mattermost" in json.loads(body)["result"]["instructions"]
    sid = h["mcp-session-id"]
    agent_s = {**agent, "Mcp-Session-Id": sid}
    assert req(port, "POST", {"jsonrpc": "2.0", "method": "notifications/initialized"}, agent_s)[0] == 202
    status, _, body = req(port, "POST", LIST, agent_s)
    assert status == 200 and [t["name"] for t in json.loads(body)["result"]["tools"]] == ["reply", "post", "react", "history", "search"], body
    # the session id is not a credential: another allowed device cannot use it
    ws = {"X-Forwarded-For": WORKSTATION_IP, "Mcp-Session-Id": sid}
    assert req(port, "POST", LIST, ws)[0] == 404
    status, _, _ = req(port, "POST", INIT, {"X-Forwarded-For": WORKSTATION_IP})  # user rule via device: rule
    assert status == 200
    # tool calls run against Mattermost exactly like stdio
    status, _, body = req(port, "POST", {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "post", "arguments": {"text": "from remote"}}}, agent_s)
    assert status == 200 and json.loads(body)["result"]["content"][0]["text"] == f"sent to {r.mm.channel}", body
    assert any(b.get("message") == "from remote" for _, _, _, b in r.mm.requests_to("POST", "/api/v4/posts"))
    # every request re-runs WhoIs: swap the device behind the agent's address
    r.set_whois({**WHOIS, AGENT_IP: identity("node-replacement", "agent-box", tags=["tag:agents"])})
    assert req(port, "POST", LIST, agent_s)[0] == 404, "replacement device must not inherit the session"
    r.set_whois({**WHOIS, AGENT_IP: identity("node-agent", "agent-box", tags=["tag:revoked"])})
    assert req(port, "POST", LIST, agent_s)[0] == 403, "revoked tag denied on the next request"
    r.set_whois(WHOIS)
    assert req(port, "POST", LIST, agent_s)[0] == 200
    # DELETE ends the session
    assert req(port, "DELETE", None, agent_s)[0] == 200
    assert req(port, "POST", LIST, agent_s)[0] == 404
    # every denial logged once, with no identity details
    denials = [l for l in r.server.err_lines if "inbound denied" in l]
    assert len(denials) == 8, denials
    assert all(l.endswith("inbound denied: unknown or disallowed tailnet identity") for l in denials)
    assert AGENT_IP not in r.stderr() and "node-agent" not in r.stderr()
    with open(os.path.join(r.ts_dir, "fake-whois.log")) as f:
        assert "/localapi/v0/whois?addr=fd7a%3A115c%3Aa1e0%3A%3A21" in f.read()
    # stdio is unaffected
    assert len(r.server.request("tools/list")["result"]["tools"]) == 5


@scenario
def notifications_reach_remote_event_streams_and_stdio(runs):
    r = start(runs, base_env)
    port = r.backend_port()
    r.server.init()
    assert e2e.connected(r.mm)
    agent = {"X-Forwarded-For": AGENT_IP}
    _, h, _ = req(port, "POST", INIT, agent)
    sid = h["mcp-session-id"]
    s = socket.create_connection(("127.0.0.1", port), timeout=10)
    s.sendall(f"GET /mcp HTTP/1.1\r\nHost: x\r\nAccept: text/event-stream\r\nX-Forwarded-For: {AGENT_IP}\r\nMcp-Session-Id: {sid}\r\n\r\n".encode())
    buf = b""
    while b"\r\n\r\n" not in buf:
        buf += s.recv(4096)
    assert buf.startswith(b"HTTP/1.1 200") and b"text/event-stream" in buf, buf
    # a second stream for the same session conflicts
    status, _, _ = req(port, "GET", None, {**agent, "Mcp-Session-Id": sid, "Accept": "text/event-stream"})
    assert status == 409
    time.sleep(0.2)
    r.mm.send_posted(e2e.mk_post("live-remote", 1751554800000, r.mm.channel, message="hello both"))
    buf = buf.split(b"\r\n\r\n", 1)[1]
    deadline = time.time() + 5
    while b"\n\n" not in buf and time.time() < deadline:
        buf += s.recv(4096)
    event = buf.decode()
    assert event.startswith("event: message\ndata: "), event
    msg = json.loads(event.split("data: ", 1)[1].split("\n", 1)[0])
    assert msg["method"] == "notifications/claude/channel" and msg["params"]["content"] == "hello both", msg
    assert [n["content"] for n in r.server.notifications("notifications/claude/channel", wait=1)] == ["hello both"]
    s.close()


@scenario
def stdin_eof_keeps_serving_remote_clients(runs):
    r = start(runs, base_env)
    port = r.backend_port()
    r.server.proc.stdin.close()
    time.sleep(0.5)
    assert r.server.proc.poll() is None, "still running for remote clients"
    status, _, _ = req(port, "POST", INIT, {"X-Forwarded-For": AGENT_IP})
    assert status == 200
    assert any("still serving remote MCP clients" in l for l in r.server.err_lines)
    r.server.proc.send_signal(signal.SIGINT)
    assert exited(r) == 0
    assert not os.path.exists(os.path.join(r.ts_dir, "owner.lock"))


@scenario
def child_exit_terminates_the_bridge(runs):
    r = start(runs, base_env)
    r.backend_port()
    pid = int(subprocess.check_output(["pgrep", "-f", f"statedir={os.path.realpath(r.ts_dir)}"]).split()[0])
    os.kill(pid, signal.SIGKILL)
    assert exited(r) == 1, r.stderr()
    assert e2e.wait_until(lambda: "child tailscaled exited; terminating bridge" in r.stderr(), timeout=2)


@scenario
def startup_failures_clean_up(runs):
    # a stale lock refuses shared state before any child starts
    r = start(runs, base_env, prepare=lambda ts: os.mkdir(os.path.join(ts, "owner.lock")))
    assert exited(r) == 1
    assert e2e.wait_until(lambda: "is in use" in r.stderr(), timeout=2), r.stderr()
    assert not os.path.exists(os.path.join(r.ts_dir, "fake-tailscaled.json"))
    # `up` fails: child terminated, lock and key directory removed, key not logged
    r = start(runs, base_env, prepare=lambda ts: open(os.path.join(ts, "fake-fail-up"), "w").close())
    assert exited(r) == 1
    assert e2e.wait_until(lambda: "Tailscale command failed" in r.stderr(), timeout=2), r.stderr()
    assert os.path.exists(os.path.join(r.ts_dir, "fake-tailscaled.term"))
    assert not os.path.exists(os.path.join(r.ts_dir, "owner.lock"))
    assert not [n for n in os.listdir(r.ts_dir) if n.startswith("join-")]
    assert "PLACEHOLDER" not in r.stderr()
    # `serve reset` refused on a never-joined node (real 1.104.5: "netMap is nil")
    # is tolerated only when LocalAPI shows no saved Serve config
    r = start(runs, base_env, prepare=lambda ts: open(os.path.join(ts, "fake-fail-serve-reset"), "w").close())
    r.backend_port()
    assert [c["args"][0] for c in r.cli_calls()] == ["serve", "up", "serve"]
    r.stop()

    def saved_routes(ts):
        open(os.path.join(ts, "fake-fail-serve-reset"), "w").close()
        with open(os.path.join(ts, "fake-serve-config.json"), "w") as f:
            json.dump({"TCP": {"443": {"HTTPS": True}}}, f)
    r = start(runs, base_env, prepare=saved_routes)
    assert exited(r) == 1, "saved routes that cannot be cleared are fatal"
    assert [c["args"][0] for c in r.cli_calls()] == ["serve"], r.cli_calls()
    # Serve failure is fatal: no fallback listener
    r = start(runs, base_env, prepare=lambda ts: open(os.path.join(ts, "fake-fail-serve"), "w").close())
    assert exited(r) == 1
    assert os.path.exists(os.path.join(r.ts_dir, "fake-tailscaled.term"))


@scenario
def unset_tsnet_stdio_output_matches_the_baseline(runs):
    if not BASELINE:
        print("    (skipped: no baseline binary given)")
        return

    def transcript(binary):
        channel = "ch" + uuid.uuid4().hex[:10]
        mm = e2e.FakeMM(channel)
        state = tempfile.mkdtemp(prefix="mm-e2e-base-")
        env = {"PATH": os.environ["PATH"], "HOME": state, "MATTERMOST_URL": mm.url, "MATTERMOST_BOT_TOKEN": e2e.TOKEN,
               "MATTERMOST_CHANNEL_ID": "fixture-channel", "MATTERMOST_STATE_DIR": state}
        p = subprocess.Popen([binary], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=env)
        out = b""
        for msg in (INIT, LIST):
            p.stdin.write((json.dumps(msg) + "\n").encode())
            p.stdin.flush()
            out += p.stdout.readline()
        p.stdin.close()
        p.wait(timeout=5)
        mm.stop()
        shutil.rmtree(state, ignore_errors=True)
        shutil.rmtree("/tmp/mm-channel-dedup-fixture-channel", ignore_errors=True)
        return out

    current, baseline = transcript(BINARY), transcript(BASELINE)
    assert current == baseline and b'"tools"' in current, (current, baseline)


if __name__ == "__main__":
    for fn in SCENARIOS:
        run_scenario(fn)
    print(f"\n{sum(ok for _, ok in results)} passed, {sum(not ok for _, ok in results)} failed")
    sys.exit(0 if all(ok for _, ok in results) else 1)
