#!/usr/bin/env python3
"""Run the remote endpoint (MATTERMOST_TSNET_LISTEN) under the official MCP
Python SDK's Streamable HTTP client.

An independent interop check of the hand-rolled HTTP/1.1 + Streamable HTTP
layer: initialize -> tools/list -> tools/call over HTTP, the GET event
stream delivering `notifications/claude/channel`, and DELETE on close. The
fake tailscaled/tailscale from e2e_tsnet.py stand in for the tailnet; the
SDK client sends X-Forwarded-For itself, as Serve would.

Needs the `mcp` package (not part of the repo's toolchain):
    python3 -m venv /tmp/mcp-venv && /tmp/mcp-venv/bin/pip install mcp
    /tmp/mcp-venv/bin/python tests/mcp_sdk_http_client.py ./mattermost-mcp-roc
"""

import asyncio
import os

import anyio
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import e2e  # noqa: E402
import e2e_tsnet  # noqa: E402
from mcp import ClientSession  # noqa: E402
from mcp.client.streamable_http import create_mcp_http_client, streamable_http_client  # noqa: E402


async def main(run):
    url = f"http://127.0.0.1:{run.backend_port()}/mcp"
    seen = []

    # The SDK drops non-core notification methods (claude/channel is a Claude
    # Code extension), so tap the transport below the session.
    async def tee(source, sink):
        async with sink:
            async for item in source:
                msg = getattr(item, "message", None)
                root = getattr(msg, "root", msg)
                if getattr(root, "method", None) == "notifications/claude/channel":
                    seen.append(root.params)
                await sink.send(item)

    async with (
        create_mcp_http_client(headers={"X-Forwarded-For": e2e_tsnet.AGENT_IP}) as http,
        streamable_http_client(url, http_client=http) as streams,
        anyio.create_task_group() as tg,
    ):
        read, write = streams[0], streams[1]
        tapped_send, tapped_read = anyio.create_memory_object_stream(100)
        tg.start_soon(tee, read, tapped_send)
        async with ClientSession(tapped_read, write) as session:
            init = await session.initialize()
            print("initialize:", init.server_info.name, init.protocol_version)
            tools = await session.list_tools()
            names = [t.name for t in tools.tools]
            print("tools/list:", names)
            assert names == ["reply", "post", "react", "history", "search"], names
            res = await session.call_tool("post", {"text": "via sdk http"})
            print("tools/call post:", res.content[0].text, "is_error:", res.is_error)
            assert not res.is_error and res.content[0].text == f"sent to {run.mm.channel}"
            assert e2e.connected(run.mm)
            await asyncio.sleep(1.0)  # let the SDK open its GET event stream
            run.mm.send_posted(e2e.mk_post("sdk-live", 1751554800000, run.mm.channel, message="hello sdk"))
            deadline = time.monotonic() + 5
            while not seen and time.monotonic() < deadline:
                await asyncio.sleep(0.1)
            print("notification over GET stream:", seen[:1])
            assert seen, "notifications/claude/channel not delivered over the event stream"
        tg.cancel_scope.cancel()

if __name__ == "__main__":
    e2e_tsnet.BINARY = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "./mattermost-mcp-roc")
    run = e2e_tsnet.Run(e2e_tsnet.base_env)
    try:
        asyncio.run(main(run))
        print("OK")
    finally:
        run.stop()
