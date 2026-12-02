#!/usr/bin/env python3
"""Run the binary under the official MCP Python SDK's stdio client.

An independent check that the hand-rolled JSON-RPC framing interoperates
with a real MCP client: initialize -> tools/list -> tools/call, plus
receiving the custom `notifications/claude/channel` notification.

Needs the `mcp` package (not part of the repo's toolchain):
    python3 -m venv /tmp/mcp-venv && /tmp/mcp-venv/bin/pip install mcp
    /tmp/mcp-venv/bin/python tests/mcp_sdk_client.py ./mattermost-mcp-roc
"""

import asyncio
import os

import anyio
import shutil
import sys
import tempfile
import time

from mcp import ClientSession, StdioServerParameters
from mcp.client.stdio import stdio_client

sys.path.insert(0, os.path.dirname(__file__))
from e2e import TOKEN, FakeMM, mk_post  # noqa: E402

def attr(obj, *names):
    """SDK releases differ on camelCase vs snake_case attribute names."""
    for n in names:
        if hasattr(obj, n):
            return getattr(obj, n)
    raise AttributeError(names)


BINARY = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "./mattermost-mcp-roc")


async def main():
    mm = FakeMM("chsdk" + str(int(time.time())))
    state = tempfile.mkdtemp(prefix="mm-sdk-")
    params = StdioServerParameters(
        command=BINARY,
        env={"PATH": os.environ.get("PATH", ""), "HOME": state, "MATTERMOST_URL": mm.url,
             "MATTERMOST_BOT_TOKEN": TOKEN, "MATTERMOST_CHANNEL_ID": mm.channel, "MATTERMOST_STATE_DIR": state},
    )
    channel_events = []

    # The SDK's ClientSession drops notification methods outside the MCP core
    # (claude/channel is a Claude Code extension), so tap the transport stream
    # below the session to observe what the server actually sent.
    async def tee(source, sink):
        async with sink:
            async for item in source:
                msg = getattr(item, "message", None)
                root = getattr(msg, "root", msg)
                if getattr(root, "method", None) == "notifications/claude/channel":
                    channel_events.append(root.params)
                await sink.send(item)

    try:
        async with stdio_client(params) as (read, write), anyio.create_task_group() as tg:
            tapped_send, tapped_read = anyio.create_memory_object_stream(100)
            tg.start_soon(tee, read, tapped_send)
            async with ClientSession(tapped_read, write) as session:
                init = await session.initialize()
                info = attr(init, "server_info", "serverInfo")
                print("initialize:", info.name, info.version, "protocol", attr(init, "protocol_version", "protocolVersion"))
                print("  experimental capabilities:", sorted((init.capabilities.experimental or {}).keys()))
                tools = await session.list_tools()
                print("tools/list:", [t.name for t in tools.tools])
                res = await session.call_tool("post", {"text": "hello from the SDK client"})
                print("tools/call post:", res.content[0].text, "isError", attr(res, "is_error", "isError"))
                res = await session.call_tool("reply", {"channel_id": mm.channel, "text": " "})
                print("tools/call reply(empty):", res.content[0].text, "isError", attr(res, "is_error", "isError"))
                mm.posts = [mk_post("h1", 1751554800000, mm.channel, message="earlier")]
                res = await session.call_tool("history", {"limit": 5})
                print("tools/call history:", res.content[0].text)
                for _ in range(100):
                    if mm.open_sockets():
                        break
                    await asyncio.sleep(0.05)
                await asyncio.sleep(0.3)
                mm.send_posted(mk_post("live", 1751554800001, mm.channel, message="ping from mattermost"))
                for _ in range(40):
                    if channel_events:
                        break
                    await asyncio.sleep(0.05)
                print("notifications/claude/channel:", channel_events)
                ok = (info.name == "mattermost"
                      and [t.name for t in tools.tools] == ["reply", "post", "react", "history", "search"]
                      and len(channel_events) == 1)
                print("RESULT:", "PASS" if ok else "FAIL")
                tg.cancel_scope.cancel()
                return 0 if ok else 1
    finally:
        mm.stop()
        shutil.rmtree(state, ignore_errors=True)
        shutil.rmtree(f"/tmp/mm-channel-dedup-{mm.channel}", ignore_errors=True)


sys.exit(asyncio.run(main()))
