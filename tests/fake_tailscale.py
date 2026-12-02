#!/usr/bin/env -S python3 -I
"""Fake `tailscale` CLI for tests/e2e_tsnet.py. Stdlib only.

Appends each invocation to <statedir>/fake-cli.jsonl. For `up` it reads the
--auth-key=file:<path> file and records whether it held a tskey- value with
mode 0600 inside a 0700 directory (never the key itself). A file
<statedir>/fake-fail-<subcommand> makes that subcommand exit 1.
"""

import json
import os
import stat
import sys

args = sys.argv[1:]
sock = next(a.split("=", 1)[1] for a in args if a.startswith("--socket="))
statedir = os.path.dirname(sock)
rest = [a for a in args if not a.startswith("--socket=")]
entry = {"args": rest, "env_keys": sorted(os.environ)}
if rest and rest[0] == "up":
    key_arg = next((a for a in rest if a.startswith("--auth-key=")), "")
    path = key_arg.removeprefix("--auth-key=file:")
    try:
        with open(path) as f:
            key = f.read()
        entry["key_file"] = path
        entry["key_ok"] = key.startswith("tskey-")
        entry["key_mode"] = oct(stat.S_IMODE(os.stat(path).st_mode))
        entry["key_dir_mode"] = oct(stat.S_IMODE(os.stat(os.path.dirname(path)).st_mode))
    except OSError as e:
        entry["key_error"] = str(e)
with open(os.path.join(statedir, "fake-cli.jsonl"), "a") as f:
    f.write(json.dumps(entry) + "\n")
sub = "-".join(rest[:1] + ([rest[1]] if rest[:1] == ["serve"] and len(rest) > 1 and not rest[1].startswith("-") else []))
sys.exit(1 if os.path.exists(os.path.join(statedir, f"fake-fail-{sub}")) else 0)
