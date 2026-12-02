#!/usr/bin/env python3
"""Startup latency, RSS and idle CPU for a mattermost-channel server.

Usage: python3 tests/measure.py <command...>
  e.g. python3 tests/measure.py ./mattermost-mcp-roc
       python3 tests/measure.py bun /path/to/reference/server.ts

Runs the command against the fake Mattermost from e2e.py and reports:
time to the initialize response, time to the websocket auth frame, RSS of
the process tree after settling, and CPU used over 10s of idle.
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(__file__))
from e2e import TOKEN, FakeMM, wait_until  # noqa: E402


def tree(pid):
    pids = [pid]
    for p in os.listdir("/proc"):
        if p.isdigit():
            try:
                with open(f"/proc/{p}/stat") as f:
                    if int(f.read().rsplit(")", 1)[1].split()[1]) == pid:
                        pids += tree(int(p))
            except (OSError, ValueError, IndexError):
                pass
    return pids


def rss_kb(pid):
    with open(f"/proc/{pid}/status") as f:
        return next(int(l.split()[1]) for l in f if l.startswith("VmRSS:"))


def cpu_ticks(pid):
    with open(f"/proc/{pid}/stat") as f:
        fields = f.read().rsplit(")", 1)[1].split()
    return int(fields[11]) + int(fields[12])


def main():
    cmd = sys.argv[1:] or ["./mattermost-mcp-roc"]
    mm = FakeMM("chmeasure" + str(os.getpid()))
    state = tempfile.mkdtemp(prefix="mm-measure-")
    env = {"PATH": os.environ.get("PATH", ""), "HOME": state, "MATTERMOST_URL": mm.url, "MATTERMOST_BOT_TOKEN": TOKEN,
           "MATTERMOST_CHANNEL_ID": mm.channel, "MATTERMOST_STATE_DIR": state}
    t0 = time.perf_counter()
    proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=env)
    proc.stdin.write(b'{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"m","version":"0"}}}\n')
    proc.stdin.flush()
    json.loads(proc.stdout.readline())
    t_init = time.perf_counter() - t0
    wait_until(lambda: any(f.get("action") == "authentication_challenge" for f in mm.ws_frames), timeout=10, step=0.002)
    t_ws = time.perf_counter() - t0
    time.sleep(3)
    pids = tree(proc.pid)
    rss = sum(rss_kb(p) for p in pids)
    c0 = sum(cpu_ticks(p) for p in pids)
    time.sleep(10)
    c1 = sum(cpu_ticks(p) for p in tree(proc.pid))
    hz = os.sysconf("SC_CLK_TCK")
    print(f"command: {' '.join(cmd)}")
    print(f"  initialize response: {t_init * 1000:.0f} ms after spawn")
    print(f"  websocket authenticated: {t_ws * 1000:.0f} ms after spawn")
    print(f"  RSS after settling: {rss / 1024:.1f} MiB across {len(pids)} process(es)")
    print(f"  idle CPU: {(c1 - c0) / hz * 1000 / 10:.1f} ms per second")
    proc.stdin.close()
    try:
        proc.wait(timeout=3)
    except subprocess.TimeoutExpired:
        proc.kill()
    mm.stop()
    shutil.rmtree(state, ignore_errors=True)
    shutil.rmtree(f"/tmp/mm-channel-dedup-{mm.channel}", ignore_errors=True)


main()
