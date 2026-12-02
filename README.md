# mattermost-mcp-roc

A port of [janus](https://github.com/nullvariable/janus)'s `mattermost-channel` MCP server to [Roc](https://roc-lang.org): one Mattermost channel bridged to an MCP agent runtime over stdio, with the production resilience stack — websocket ping keepalive (half-dead socket detection), exponential reconnect backoff, last-seen persistence with ordered backfill, and cross-process post dedupe.

Inbound Mattermost posts become `notifications/claude/channel` notifications; the agent answers through five MCP tools (`reply`, `post`, `react`, `history`, `search`) that call the Mattermost REST API.

**Status: working port, `ws://` only.** All 14 behaviours in the [port brief](docs/PORTING.md) are implemented and tested. The main limitation is that **`wss://` / `https://` Mattermost is not supported**: Roc's basic-cli platform has TLS only inside its HTTP client, not for raw sockets. The server exits with a clear error if `MATTERMOST_URL` is https. The engineering log, with every wall hit and every deviation from the reference, is in [PORT-NOTES.md](PORT-NOTES.md).

Why port a working server? The TypeScript original accumulated its behaviors from real production failures — dead websockets that never reset, duplicate delivery across processes, posts lost during reconnects. Re-deriving the same guarantees in a new language is both a hardening exercise and a benchmark: what does this kind of infrastructure glue look like in Roc, Go, or TypeScript when each has to earn the same behaviors?

## Build and test

Requires Roc 0.1.0 (`roc version` → `Roc compiler version 0.1.0`). The platform and packages download on first build.

```sh
roc build src/main.roc --output=./mattermost-mcp-roc   # ~15s, 6.2 MB static binary
roc test src/main.roc                                 # 245 pure tests
python3 tests/e2e.py ./mattermost-mcp-roc             # 21 end-to-end scenarios (stdlib Python)
python3 tests/e2e_tsnet.py ./mattermost-mcp-roc       # 10 Tailscale-auth scenarios (fake tailscaled)
scripts/check.sh                                      # all four
```

`roc test` runs the pure modules, including a fake-Mattermost simulator that drives the real websocket client state machine through the reference's seven client tests and the remaining resilience behaviours. `tests/e2e.py` runs the built binary against a fake Mattermost (REST plus an RFC 6455 websocket) over real sockets and stdio. `tests/mcp_sdk_client.py` and `tests/mcp_sdk_http_client.py` check interop with the official MCP Python SDK's stdio and Streamable HTTP clients; they need `pip install mcp`, see the file headers.

## Run

The server is a stdio child of an MCP client and is configured entirely by environment variables:

| var | default | meaning |
|-----|---------|---------|
| `MATTERMOST_URL` | required | base URL, `http://` only (see status) |
| `MATTERMOST_BOT_TOKEN` | required | bot bearer token |
| `MATTERMOST_CHANNEL_ID` | required | the one channel this server bridges |
| `MATTERMOST_STATE_DIR` | `~/.claude/channels/mattermost` | state dir |
| `MATTERMOST_PING_INTERVAL_MS` | `30000` | websocket keepalive interval; `0` disables |
| `MATTERMOST_ALLOW_SYSTEM_EVENTS` | unset | `all`, or comma-separated `system_*` types to forward (default: drop all) |
| `MATTERMOST_INBOUND_PREFIX` | unset | standing instruction prepended to every inbound post, blank-line separated |
| `MATTERMOST_TSNET_*` | unset | optional Tailscale identity auth: `LISTEN` + `ALLOW` serve the same MCP to tailnet devices over HTTPS; `EXPECT_MM_DEVICE` is rejected on this platform. See [docs/tailscale-auth.md](docs/tailscale-auth.md) |

The state dir may hold:
- `.env`: `KEY=VALUE` lines. Real env vars win.
- `access.json`: `{"allowFrom": ["<user id>"], "policy": "open" | "allowlist"}`. A missing or corrupt file means open.
- `last-seen-<channel id>.json`: written by the server.

Cross-process claims live in `/tmp/mm-channel-dedup-<channel id>/`. If any required var is missing, the server prints an error to stderr and exits 1. Logs go to stderr; stdout carries only protocol.

Example Claude Code `.mcp.json` (placeholders only):

```json
{
  "mcpServers": {
    "mattermost": {
      "command": "/path/to/mattermost-mcp-roc",
      "env": {
        "MATTERMOST_URL": "http://mattermost.example.internal:8065",
        "MATTERMOST_BOT_TOKEN": "<bot-token>",
        "MATTERMOST_CHANNEL_ID": "<channel-id>"
      }
    }
  }
}
```

Claude Code only surfaces `notifications/claude/channel` when the server is loaded as a development channel (`claude --dangerously-load-development-channels server:mattermost`). Other MCP clients still get the five tools. Strict SDK clients drop the channel notifications as non-core methods.

## Out of scope

These parts of the reference were not ported, by design (see the brief):

- **tmux inject mode.** Everything gated on `MATTERMOST_INJECT_TARGET`: pane idle detection, the `/queue` prefix, the send-keys Enter-gap, `!` direct commands, `classifyInbound`. Inbound posts are delivered only as `notifications/claude/channel`.
- **Attachment downloads.** `MATTERMOST_FILE_DIR` / `MATTERMOST_IMAGE_DIR`, `[image: …]` / `[file: …]` refs, `getFileInfo` / `downloadFile`. A post's message text is forwarded; its files are not.
- **GlitchTip/Sentry.** Replaced with stderr logging.
- **Cross-process typing stop-marker** (`fs.watch` on `/tmp/mattermost-typing`). The single-process typing indicator is implemented.
- **`wss://`.** Not a scope decision but an ecosystem gap; see [PORT-NOTES.md](PORT-NOTES.md).

MIT license. See [LICENSE](LICENSE).
