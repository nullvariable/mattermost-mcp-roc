# Port brief: mattermost-channel → Roc

You are porting janus's `mattermost-channel` MCP server (TypeScript on Bun) to **Roc**.
This repo is the Roc port. The reference implementation lives at
`/home/nullvariable/projects/janus-public/mattermost-channel/` — **READ-ONLY. Never
modify anything outside this repo.**

Read these first, in order:

1. `mattermost.ts` — Mattermost REST + websocket client, including the entire
   resilience stack (ping keepalive, single loss handler, backoff, last-seen
   persistence, backfill, live-hold, delivered-ids dedupe)
2. `server.ts` — the MCP server, tool handlers, and inbound pipeline
   (the tmux-inject paths are OUT of scope — see below)
3. `inbound.ts` — pure helpers, plus their tests in `inbound.test.ts`
4. `mattermost.test.ts` — the seven client behaviors this port MUST reproduce
5. `/home/nullvariable/projects/janus-public/docs/tui-mcp-bridge.md` — the
   production context that produced these behaviors

## What this server is

A stdio MCP server that bridges exactly one Mattermost channel to an agent
runtime. Inbound Mattermost posts become MCP `notifications/claude/channel`
notifications; the agent replies through MCP tools that call the Mattermost
REST API. It runs as a child process of an MCP client (Claude Code, Hermes,
anything speaking MCP over stdio) and is configured entirely by environment
variables.

## MCP contract (hand-rolled — no Roc MCP SDK exists)

JSON-RPC 2.0 over stdin/stdout, line-delimited per the MCP stdio transport
(one JSON object per line). All logging goes to **stderr** — stdout is protocol-only.

On `initialize`, respond with `protocolVersion` echoing the client's,
`capabilities: { tools: {}, experimental: { "claude/channel": {},
"claude/channel/permission": {} } }`, `serverInfo: { name: "mattermost",
version: "0.1.0" }`, and the `instructions` text (port it from
`server.ts` `INSTRUCTIONS` — the five tools and the "stay silent" rule).
Then respond to the `notifications/initialized` notification (no reply needed).

**tools/list** must return these five tools with identical names, schemas, and
descriptions (see `server.ts`):

| tool     | required args       | optional |
|----------|---------------------|----------|
| `reply`  | `channel_id`, `text`| — |
| `post`   | `text`              | — |
| `react`  | `post_id`, `emoji`  | — |
| `history`| —                   | `limit` (number, default 50, max 200) |
| `search` | `query`             | — |

**tools/call** semantics:

- `reply`/`post`: empty or whitespace-only `text` returns
  `{content:[{type:"text",text:"error: <tool> text is empty. Do not call the <tool> tool with empty text — stay silent instead."}], isError:true}`.
  Otherwise POST to Mattermost; success → `{content:[{type:"text",text:"sent"}], isError:false}`.
  Failure → `{content:[{type:"text",text:"error: <message>"}], isError:true}`.
- `react`: needs both `post_id` and `emoji`; strip surrounding `:` from emoji.
- `history`: fetch recent posts, resolve usernames, format oldest→newest.
- `search`: empty query is an error; results filtered to this channel,
  prefixed with `N match(es) for "query":\n`.

**Outbound notifications** (server → client, JSON-RPC notifications):

- `notifications/claude/channel` with
  `{content, meta: {channel_id, post_id, user_id, username, ts}}` for every
  inbound post that passes gating (below). `ts` is `create_at` as ISO 8601.
- `notifications/claude/channel/permission` with
  `{request_id, behavior: "allow"|"deny"}` when an inbound post matches the
  permission-verdict regex: `^\s*(y|yes|n|no)\s+([a-km-z]{5})\s*$` (case
  insensitive; note the alphabet excludes lowercase `l`). A matching post is
  consumed as a verdict and NOT forwarded as chat.

## Mattermost wire protocol

All REST calls: `Authorization: Bearer $MATTERMOST_BOT_TOKEN` header.

| call | method + path | body / notes |
|------|---------------|--------------|
| bot user id | `GET /api/v4/users/me` | returns `{id}`; used for echo-filtering and reactions |
| post message | `POST /api/v4/posts` | `{channel_id, message}` |
| react | `POST /api/v4/reactions` | `{user_id: botId, post_id, emoji_name}` |
| channel posts | `GET /api/v4/channels/{id}/posts?per_page=N` | returns `{order: [id…], posts: {id: post}}`, newest-first |
| channel team | `GET /api/v4/channels/{id}` | returns `{team_id}`; cache it |
| search | `POST /api/v4/teams/{teamId}/posts/search` | `{terms, is_or_search: false}`; filter results to this channel |
| usernames | `POST /api/v4/users/ids` | body is a JSON array of ids; best-effort, failures → empty map |
| typing | `POST /api/v4/users/{botId}/typing` | `{channel_id}`; best-effort, never fatal |

Websocket: connect to `{MATTERMOST_URL with http→ws}/api/v4/websocket`, then send
`{"seq": N, "action": "authentication_challenge", "data": {"token": …}}` where
`seq` is a monotonically increasing counter starting at 1. Inbound frames are
JSON; relevant event: `event == "posted"` with `broadcast.channel_id` matching
ours, and `data.post` a **string** containing JSON: `{id, channel_id, user_id,
message, create_at (ms epoch), root_id, type?, file_ids?, metadata?}`, plus
`data.sender_name`. Any parse failure is silently ignored.

## Resilience behaviors — the point of this port

These are enumerated in `mattermost.ts` and tested in `mattermost.test.ts`.
Every one must be ported and each must have a test proving it:

1. **Ping keepalive**: every `MATTERMOST_PING_INTERVAL_MS` (default 30000) send
   `{"seq": N, "action": "ping"}`. ANY inbound frame (not just pong replies)
   clears the awaiting-flag. If a tick fires while still awaiting, the socket
   is half-dead (e.g. server bounced without a TCP reset): tear it down and
   reconnect. `0` disables keepalive.
2. **Exactly one loss handler per socket**: a real close event and a
   keepalive teardown share a single `onLoss`; reconnect is scheduled at most
   once per socket. (The reference impl guards with a `lost` boolean.)
3. **Exponential backoff**: reconnect delay starts at 1s, doubles per failure,
   caps at 30s, and RESETS to 1s on a successful connection.
4. **Last-seen persistence**: after every delivered post, write
   `{create_at, post_id}` to the state file. Never move the position backwards.
5. **Backfill on every (re)connect**: fetch the newest-first channel posts
   (per_page 50). First-ever connect (no state file): record the current
   newest position WITHOUT replaying history. Otherwise deliver posts with
   `create_at > last.create_at`, `id != last.post_id`, and not the bot's own,
   oldest-first.
6. **Live-hold**: posts arriving from the websocket while a backfill is
   running are queued, then flushed after backfill completes (ordering
   preserved; delivered-ids dedupes overlap).
7. **Delivered-ids dedupe**: in-memory set of delivered post ids (cap ~500,
   evict oldest) — prevents double delivery from echo, backfill+live overlap.
8. **Cross-process dedupe**: some runtimes start this MCP server twice with
   its own child each. Claim each post_id atomically by creating
   `/tmp/mm-channel-dedup-$CHANNEL_ID/$POST_ID` with O_EXCL semantics —
   create wins, EEXIST means another process claimed it: skip. Prune the dir
   to the 500 newest entries.
9. **System-event filter**: posts whose `type` starts with `system_` (join/
   leave/header-change noise) are dropped, unless `MATTERMOST_ALLOW_SYSTEM_EVENTS`
   is `all` or a comma-separated type list. Checked before anything else.
10. **Sender gating**: `access.json` in the state dir holds
    `{allowFrom: [userId…], policy: "open"|"allowlist"}`. `open` lets
    everyone through; `allowlist` only listed ids. Missing/corrupt file → open.
11. **Typing indicator**: while waiting for the agent, POST typing every 4s,
    hard stop at 5 minutes, cleared by any reply/post/react tool call.
    (The cross-process stop-marker file broadcast is OPTIONAL — see below.)
12. **Empty text is an error** (see tools/call above).
13. **Permission relay**: on a `notifications/claude/channel/permission_request`
    notification from the client, POST a prompt to the channel asking the user
    to reply `yes <id>` / `no <id>`; inbound verdict replies map back to
    `notifications/claude/channel/permission` (above).
14. **formatChannelPosts**: history/search render oldest→newest as
    `[YYYY-MM-DD HH:MM] username: text`, newlines collapsed, unknown users as
    `user:<first 8 chars>`, blank messages as `(no text / attachment)`.

## Configuration (env vars; same names and defaults as the TS reference)

| var | default | meaning |
|-----|---------|---------|
| `MATTERMOST_URL` | required | base URL, no trailing slash |
| `MATTERMOST_BOT_TOKEN` | required | bot bearer token |
| `MATTERMOST_CHANNEL_ID` | required | the one channel this server bridges |
| `MATTERMOST_STATE_DIR` | `~/.claude/channels/mattermost` | state dir (below) |
| `MATTERMOST_PING_INTERVAL_MS` | `30000` | keepalive interval; `0` disables |
| `MATTERMOST_ALLOW_SYSTEM_EVENTS` | unset | `all` or comma-separated `system_*` types |
| `MATTERMOST_INBOUND_PREFIX` | unset | standing instruction prepended to every inbound post (blank line separator; empty prefix is a byte-identical no-op) |

Missing any required var at startup → clear error to stderr, exit 1.

State dir contents (create as needed): `.env` (optional KEY=VALUE loader —
real env vars win), `last-seen-$CHANNEL_ID.json`, `access.json`.
Also create `/tmp/mm-channel-dedup-$CHANNEL_ID` and `/tmp/mattermost-typing`
if you implement the optional typing broadcast.

## Out of scope (do NOT port; document in PORT-NOTES.md)

- **tmux inject mode** — everything gated on `MATTERMOST_INJECT_TARGET`:
  pane idle detection, `/queue` prefix, send-keys Enter-gap dance, `!`
  direct commands, `classifyInbound`. It exists to drive TUI runtimes and is
  container-specific. This port delivers inbound posts ONLY via
  `notifications/claude/channel`.
- **Attachment downloads** (`MATTERMOST_FILE_DIR`, image/file refs,
  `getFileInfo`/`downloadFile`) — stretch goal only; the REST plumbing for it
  may be omitted. If you do it, keep it cleanly separated.
- **GlitchTip/Sentry** — replace with stderr logging. Do not add a dependency.
- **Cross-process typing stop-marker** (fs.watch on /tmp/mattermost-typing) —
  optional; the single-process typing indicator IS in scope.

## Tests

Port every behavior tested in `mattermost.test.ts` (the 7 client behaviors)
and the in-scope parts of `inbound.test.ts` (system-event allowlist/suppression,
inbound prefix, formatChannelPosts). The reference tests run against an in-process
fake Mattermost server (see `mattermost.test.ts` for the shape) — do the
equivalent in Roc so the tests exercise the real client code paths. `roc test`
must pass with zero failures.

## Roc-specific guidance

- Toolchain: Roc 0.1.0 (released 2026-11-30 — the first stable release) is
  installed, binary on PATH as `roc` (check `roc version`). If it's missing or
  broken, fetch the 0.1.0 linux-x86_64 tarball from
  github.com/roc-lang/roc/releases into `~/toolchains/` and symlink the binary
  into `~/.local/bin/`. Record the exact version in PORT-NOTES.md.
- Platform: `basic-cli` (stdin/stdout/argv/env/file system).
- There is no Roc MCP SDK and possibly no websocket client package — check
  what exists (packages.roc-lang.org or the community). If websocket is
  missing, hand-roll the RFC 6455 client (HTTP Upgrade handshake + masked
  client frames + frame parsing). If no TLS client exists in the ecosystem,
  support `ws://` only and fail `wss://` with a clear "not supported yet —
  ecosystem lacks TLS" error. That's an honest, documented limitation, not a
  failure: the benchmark runs against a local Mattermost over plain HTTP.
- Prefer ecosystem packages over hand-rolling where they exist; keep total
  dependencies minimal either way.
- Pre-1.0 language: things will be rough. When you hit a compiler/platform
  wall, make the smallest honest choice and write it down.

## PORT-NOTES.md (required deliverable)

An honest engineering log of the port, written for a writeup that will be
published: toolchain version + install friction, what the ecosystem gave you
vs. what you hand-rolled, every wall you hit (compiler, platform, missing
package) with how you got around it, final LOC (port vs. reference), binary
size, build time, startup characteristics, and a short "what Roc needs to make
this trivial" list. No fluff; findings only.

## Definition of done

- `roc build` produces a working binary; `roc test` is green (all ported tests)
- The server runs under a real MCP stdio client: initialize → tools/list →
  tools/call all work
- README.md: what it is, status, build & run instructions, the env table,
  an example MCP client config, explicitly listed out-of-scope items
- PORT-NOTES.md complete
- Everything committed to main with meaningful messages; no secrets (placeholders
  only); MIT license file preserved

When you are done, print a summary of: test results, what passed, what's
stubbed, what's missing, and the honest gaps.
