# PORT-NOTES: mattermost-channel → Roc

Engineering log of porting janus's `mattermost-channel` MCP server (TypeScript on Bun, ~1,100 in-scope lines) to Roc 0.1.0. Findings only.

## Toolchain

- **Compiler.** `roc version` → `Roc compiler version 0.1.0`, linux x86_64. It is a single 289 MB binary under `~/toolchains/roc-linux_x86_64-0.1.0/`, symlinked to `~/.local/bin/roc`. It was preinstalled, so there was no install friction.
- **Platform and packages.**
  - [basic-cli 0.28.1](https://github.com/roc-lang/basic-cli/releases/tag/0.28.1) (2026-11-13), the newest release. It works with 0.1.0.
  - Its `Http` module needs the [roc-lang/http 1.0.0](https://github.com/roc-lang/http) package in the app header for the `Request`/`Response`/`Method` types.
  - Packages are referenced by URL plus content hash, download on first build, and are cached afterwards.
  - packages.roc-lang.org did not resolve in DNS from this machine. The package URLs came from GitHub release pages.
- **Docs.** The basic-cli docs at roc-lang.github.io/basic-cli/0.28.1/ are accurate. For the builtins, `src/build/roc/Builtin.roc` in the compiler repo was the fastest reference for exact names and signatures. Several functions I expected from older Roc are absent or renamed (see walls).

## What the ecosystem provided vs. what was hand-rolled

| need | source |
|---|---|
| stdio, env, files, dirs, mtime | basic-cli `Stdout`/`Stderr`/`Env`/`Path` |
| O_EXCL create for the cross-process claim | basic-cli `File.open_writer!(path, RequireNew, {})` returns `PathErr(AlreadyExists, _)`. This is a direct equivalent of `openSync(path, 'wx')`. |
| HTTP client (REST calls) | basic-cli `Http.send!`: HTTP/1.1, with TLS via rustls and bundled WebPKI roots |
| raw TCP with per-read timeouts | basic-cli `Tcp.connect!`, `Connection.with_timeout`, `read_up_to!`, `read_line!`. A timed-out read consumes nothing, which makes polling safe. |
| monotonic clock, RNG seed | basic-cli `Monotonic`, `Random.seed_u64!` |
| dynamic JSON (JSON-RPC ids, tool args, Mattermost payloads) | `JsonValue` from [roc-mcp-sdk 0.0.3](https://github.com/Karakatiza666/roc-mcp-sdk). It is the only module used from that package. |
| MCP protocol | **hand-rolled** (`src/Mcp.roc`, ~260 lines). roc-mcp-sdk exists, but its `Stdio.serve!` owns the main loop, and this server must multiplex stdin, the websocket and timers in one loop. |
| websocket client | **hand-rolled** RFC 6455 (`src/Ws.roc`, ~250 lines): Upgrade request, base64 key, masked client frames, an incremental decoder with fragmentation, and ping→pong. `Karakatiza666/roc-websocket` exists, but it ships only a basic-webserver adapter, I did not verify it on 0.1.0, and a client codec is small. |
| TLS for the websocket | **missing.** `wss://` is rejected at startup with a clear error. |
| SHA-1 (to verify `Sec-WebSocket-Accept`) | **missing.** The handshake checks only for the `101` status. |
| ISO-8601 from epoch ms, the permission-verdict regex, the `.env` regex, the newline-collapse regex | **hand-rolled.** There is no regex engine; each regex became a small pure function with tests. |
| concurrency | **none available.** basic-cli has no threads, async, select or poll. See the architecture section. |

Total dependencies: 1 platform and 2 packages. `roc loc src/main.roc` reports 2,677 application lines (2,169 without comments or blank lines) and 9,713 dependency lines.

## Architecture forced by the platform

The reference is callback-driven: a websocket `onmessage`, `setInterval` for pings and typing, `setTimeout` for reconnects, and an async fetch for backfill, all running concurrently with the MCP SDK's stdin reader. basic-cli has none of that. The port therefore has two layers.

1. **A pure state machine** (`src/Client.roc`) for the whole resilience stack in `mattermost.ts`.
   - Inputs are events: `Start`, `Stop`, `Tick(now)`, `Opened(id)`, `Received(id, Text|Activity)`, `Lost(id)`, `BackfillFetched`, `NamesResolved`.
   - Outputs are commands: `OpenSocket`, `CloseSocket`, `SendWs`, `FetchBackfill`, `ResolveNames`, `Deliver`, `RecordPosition`, `Log`.
   - Socket ids replace the reference's per-socket `lost` closure. A loss event for anything but the current socket is ignored, so a keepalive teardown and a later close event can schedule only one reconnect.
2. **A single-threaded poll loop** (`src/main.roc`). Each iteration does four things:
   - (a) It reads stdin with a 25–50 ms timeout. basic-cli's `Stdin` has no timeout or non-blocking read, so stdin is read through a spawned `cat` child (`Cmd.new("cat").stdin(Inherit).stdout(Pipe)`), whose `Child.read!(Duration)` does take a timeout. This is a workaround, and it costs one extra process of about 1 MiB.
   - (b) It reads the websocket with a 25 ms `Tcp` timeout.
   - (c) It runs a pending backfill.
   - (d) It ticks the timers off `Monotonic`.

Consequences, all deliberate:

- **Timers have about 50 ms resolution.** That is irrelevant at 30 s ping and 4 s typing intervals.
- **Network calls block the loop.** HTTP calls (tool calls, backfill, typing) and the websocket connect/handshake hold the loop for their duration (HTTP timeout 15 s, connect 5 s). Stdin and websocket bytes queue in the kernel meanwhile. The loop always reads the socket before it ticks, so a pong that arrived during a stall clears the awaiting flag before the keepalive check runs. A long tool call can't cause a false half-dead verdict.
- **Live-hold in the real shell.** The reference's hold window is the async backfill fetch. Here, `FetchBackfill` is deferred by one loop iteration, so frames already on the wire at connect time are read while `backfilling` is true and are held. Frames that arrive during the blocking fetch sit in the kernel buffer and are read after the fetch; delivered-ids dedupe covers that overlap. The hold itself, including ordering and the flush after a failed backfill, is tested deterministically in the simulator.

## Tests

- **`roc test src/main.roc`: 116 passed, 0 failed** (13 ms, 0.3 s with `--no-cache`).
  - `src/ClientTest.roc` is the counterpart of `makeMockMM`: a fake Mattermost plus a virtual clock advancing in 10 ms steps, executing the Client's commands the way the shell does.
    - It ports all seven `mattermost.test.ts` cases with the same timings: 40 ms pings, 20 ms reconnect, and 180/200/250/400 ms runs.
    - It adds tests for:
      - any frame clearing the awaiting flag
      - `0` disabling keepalive
      - one loss per socket (teardown, then a late close)
      - stale-socket close events
      - the exact backoff sequence 1→2→4→8→16→30→30 s, then reset on open
      - no reconnect after disconnect
      - the position never moving backwards
      - backfill on every reconnect
      - live-hold ordering
      - echo and duplicate filtering
      - the 500-id cap with eviction
      - garbage and other-channel frames
      - a failed backfill still flushing held posts
  - The in-scope `inbound.test.ts` cases are ported in `src/Inbound.roc`: system-event suppression and allowlist, the inbound prefix, and `formatChannelPosts`.
  - Also tested:
    - the permission verdict
    - the ISO formatter
    - the `.env` parser
    - access gating
    - the websocket codec (RFC 6455 §5.7 vectors)
    - MCP framing and validation
    - typing
- **Mutation checks.**
  - Disabling the half-dead branch makes 2 simulator tests fail: the half-dead reconnect test and the one-loss-handler test.
  - Making `AlreadyExists` count as claimed makes the two-process e2e scenario fail, because both processes deliver all 5 posts.
- **`python3 tests/e2e.py`: 21 passed, 0 failed** (about 35 s). This runs the real binary against a stdlib-Python fake Mattermost (REST plus an RFC 6455 server that rejects unmasked client frames). It covers:
  - the MCP handshake and catalogue
  - the auth challenge seq and token
  - reply, post and react bodies and headers
  - empty-text and REST errors
  - history and search formatting, the limit clamp, and the team-id cache
  - live notifications with meta and the ISO ts
  - system-event filtering in both modes
  - the prefix and the allowlist
  - the permission relay in both directions
  - first-connect position recording
  - backfill order and bot-post skipping
  - a post arriving both live and via backfill being delivered once
  - ping cadence
  - half-dead teardown, then reconnect, then backfill of a post missed while deaf
  - a server close, then a reconnect after about 1 s with a single loss log
  - two processes delivering each post exactly once
  - 4 s typing repeats cleared by a reply
  - dedup-dir pruning to the 500 newest
  - the `.env` loader
  - exit 1 on missing config

  The same 21 pass against `--opt=dev` and `--opt=size` builds.
- **`tests/mcp_sdk_client.py`**, under the official MCP Python SDK 2.3.0 `ClientSession`: initialize, tools/list and tools/call (`post`, empty `reply`, `history`) pass. That SDK **drops** `notifications/claude/channel` as a non-core method, at debug log level only, so the script taps the transport to show the frame is on the wire and well-formed. This is expected for a Claude Code extension, not a port defect.
- I did not test against a live Mattermost, or under Claude Code with development channels loaded.

`roc test` cannot run effects, so the reference's style of test (real `Bun.serve` HTTP and websocket in-process) has no direct Roc equivalent. That is why the tests are split into a pure simulator for the logic and an out-of-process harness for the I/O.

## Deviations from the reference (intentional, small)

- **Cross-process dedupe applies to the notification path.** In the reference, the O_EXCL claim (`alreadyInjected`) is called only on the tmux-inject path, which is out of scope here. The brief requires the behaviour, so the claim runs after system-event and sender gating and before the typing indicator and the notification. A post that a sibling process already claimed starts no typing and emits nothing.
- **`post` returns `sent to <channel_id>`.** This follows server.ts. The brief's summary table says `sent`; `reply` returns `sent`. `react` returns `reacted`. Successful results carry an explicit `isError: false`, as the brief specifies; the reference's SDK omits the field.
- **Unknown tool calls are JSON-RPC errors.** They return code -32603 with `unknown tool: <name>`, which is what the TS SDK does with the reference's `throw`. Unknown methods return -32601.
- **The server exits 0 when stdin closes.** The reference stayed alive while its websocket was open. Exiting avoids orphaned children.
- **Startup is fatal if `GET /users/me` fails.** It exits 1 with the error, matching the reference's unhandled rejection. After startup, a down websocket only reconnects with backoff.
- **`access.json` is read once at startup**, as in the reference. Its unused writer helpers (addUser and the rest) were not ported.
- **Mattermost post ids are used verbatim as file names in the dedup dir**, as in the reference.
- **The permission-verdict regex** `/^\s*(y|yes|n|no)\s+([a-km-z]{5})\s*$/i` is hand-rolled. `\s` covers ASCII whitespace only, where the reference also matched Unicode spaces.
- **The cross-process typing stop marker** (`/tmp/mattermost-typing` with `fs.watch`) was not implemented; the brief marks it optional, and basic-cli has no file watching. The directory is not created.

## Walls hit (compiler, platform, ecosystem) and the way around each

1. **No concurrency primitive.** There are no threads, async, select or poll in basic-cli. I used the single poll loop with timeouts described above.
2. **`Stdin` has no timeout read.** I read stdin through a `cat` child, using `Child.read!(Duration)`, whose timeout appears as `Err(CmdErr(IOErr(TimedOut)))`.
3. **No TLS for raw sockets.** rustls exists inside basic-cli's `Http` but is not exposed for `Tcp`. I support `ws://` only and fail `wss://` at startup with "not supported yet — the Roc ecosystem lacks a TLS client for raw sockets".
4. **No SHA-1 or other hashing builtin.** I skipped `Sec-WebSocket-Accept` verification and check only for the `101` status line. A hand-rolled SHA-1 is about 60 lines, but it doesn't help against an adversary on a plaintext connection anyway.
5. **No dynamic JSON in the builtins.** Builtin `Json.parse` is type-directed: the target type must be known, and it can't represent "an id that is a number or a string". The builtin encoder also sorts keys alphabetically. I used roc-mcp-sdk's `JsonValue`, which preserves key order and number text, for both parsing and encoding.
6. **No regex engine.** Each of the reference's four regexes became a tested pure function.
7. **`roc test` reports passes alongside compile errors.** With a type error in a module, it still prints `N passed … 0 failed … Compilation failed with 1 error`, and on one occasion it printed `0 compiler errors` in the same block. The exit code is 1, so CI is safe, but reading the summary alone misleads.
8. **`roc build` writes a binary even when type checking fails.** It exits 1, and the binary runs until it reaches the broken code, then prints `[ROC CRASHED] runtime error`. I always check the exit code or run `roc check`.
9. **Closed record patterns.** A pattern like `Ok({ before }) => before` against `{ before, after }` is a type mismatch; patterns must name every field. I bind the record and access the field instead.
10. **Unresolved number literals in method calls.** `0x80.bitwise_or(x)` fails with "This number's type never resolved". It needs a suffix: `0x80.U8`.
11. **API names differ from older Roc and from the docs I had.**
    - There is no `List.range`, `List.keep_if_with_index` or `List.reverse`; I used `fold_with_index` and `fold_rev`.
    - `Str.join_with` exists but is not found by method dispatch on a `List(Str)`. Call it as `Str.join_with(list, sep)`.
    - `Str.drop_prefix` returns `Str`, not `Try`.
    - `Str.len` deliberately returns a `LearnAboutStringsInRoc` tag; use `to_utf8().len()`.
12. **`Env.var_str!` takes an `OsStr`.** String literals convert implicitly; `Str` variables need `OsStr.from_str`.
13. **`==` on a nominal record needs `is_eq : _` declared** in its method block.
14. **Shadowing a module-level name is reported as a duplicate definition.** Helpers named `s`, `n`, `b` and `tool` clashed with locals and had to be renamed.
15. **No `continue`.** Loops use flags or folds instead.
16. **`while Bool.True` with an inner `return` makes the trailing `Ok({})` unreachable.** That is a warning, and removing the line breaks typing, so I used a `$running` flag.
17. **Http transport errors carry raw bytes.** `HttpErr(Other(List(U8)))` must be decoded with `Str.from_utf8_lossy` to be readable.
18. **`Tcp.Connection` has no explicit `close!`.** A socket closes when its last reference is dropped. Teardown sends a close frame and then drops the record.
19. **Test discovery.** `roc test main.roc` runs expects only in modules reachable from the app. The test-only simulator module is therefore imported from `main.roc`, which produced no unused-import warning.

None of these was a compiler crash. The compiler was stable for the whole port, and its error messages were good: they named the missing method, the mismatching tag or the missing record field.

## Numbers

| | Roc port | TS reference (Bun 1.3.12) |
|---|---|---|
| production source lines (with comments) | 1,960 | ~1,090 in scope (1,583 total minus tmux-inject, attachments and Sentry) |
| test lines | 728 Roc + 784 Python harness | 401 |
| build (`--opt=speed`, default) | 15.5 s warm, 14.3 s `--no-cache` | n/a (run from source) |
| build `--opt=size` / `--opt=dev` | 3.9 s / 0.13 s | n/a |
| `roc check` / `roc test` | ~50 ms / ~0.3 s cold | |
| binary | 6.2 MB static-pie with debug info, 5.4 MB stripped. `--opt=size` gives 6.0 MB; `--opt=dev` gives 10.6 MB. | needs bun plus node_modules |
| spawn → `initialize` response | 4 ms | 460 ms |
| spawn → websocket authenticated | 4 ms (after `GET /users/me`) | 469 ms |
| RSS, settled | 12.8 MiB (server plus `cat` child) | 138.5 MiB |
| idle CPU | 2.0 ms/s (poll loop) | 5.0 ms/s |

Startup, RSS and CPU come from `tests/measure.py` against the local fake Mattermost on this machine (WSL2, Linux 6.18). They are single runs and indicative, not a benchmark suite. The extra lines over the reference come mostly from three things: the hand-rolled websocket codec and MCP layer, explicit state threading through the pure Client, and Roc's one-field-per-line record formatting.

## What Roc needs to make this trivial

1. **A concurrency story in basic-cli.** That could be `select`/poll over stdin, sockets and timers, or tasks. Most of the design effort here went into simulating an event loop.
2. **Timeout or non-blocking reads on `Stdin`.** That would remove the `cat` child.
3. **TLS for `Tcp`**, by exposing the rustls already linked for `Http`. That unlocks `wss://`.
4. **A websocket client in basic-cli**, or a maintained package with a basic-cli adapter.
5. **Builtin hashing (SHA-1/SHA-256) and base64.**
6. **A dynamic JSON value in the builtins.** `JsonValue` from roc-mcp-sdk does the job and should be standalone.
7. **A small regex or glob module.**
8. **Effectful tests** (`expect!`, or tests that may run tasks). These would let a fake server live in-process, as `bun:test` does.
9. **`roc test` summaries that don't print "passed" next to a compile error.**

## Addendum: Tailscale identity authentication

The optional `MATTERMOST_TSNET_*` feature was ported on 2026-12-02 against the TypeScript reference's locked contract. [docs/tailscale-auth.md](docs/tailscale-auth.md) records what is implemented and what is rejected, plus a deployment sketch. This section is the platform log.

### Outcome

| Part of the contract | Result |
|---|---|
| config contract (all seven variables) | implemented in full: `src/Tsnet.roc`, pure |
| client auth (`LISTEN` + `ALLOW`) | implemented: child `tailscaled`, LocalAPI over `UnixSocket`, loopback listener behind `tailscale serve`, WhoIs on every request (`src/Tailnet.roc`, `src/Remote.roc`, `main.roc`) |
| service auth (`EXPECT_MM_DEVICE`) | validated, then rejected at startup: "not supported on this platform" |

### Re-verified platform capabilities (basic-cli 0.28.1)

The brief assumed that basic-cli could not listen or speak HTTP over a Unix socket. That assumption was wrong, and the source shows it:

- **TCP listening.** `Tcp.listen!(host, port, timeout)`, `Listener.accept!({ accept_timeout, io_timeout })` and `Listener.local_port!` exist in `Tcp.roc`. Port 0 is supported, and `local_port!` reports the chosen port. A probe app accepted a real TCP client.
- **Unix sockets.** `UnixSocket.connect!` and `UnixSocket.listen!` exist in `UnixSocket.roc`. A probe spoke HTTP/1.0 over a Unix socket, and the server talks to the real tailscaled 1.104.5 LocalAPI this way.
- **Child processes.** `Child.write_bytes!`, `read!(Duration)`, `poll!`, `pid`, `kill!` and `close!`, plus `Command.clear_envs`, `envs` and `timeout`, cover the child lifecycle.
- **Files and signals.**
  - `File.open_writer!(path, RequireNew, { create_permissions: OwnerOnly })` creates the 0600 key file.
  - `Env.create_temp_dir_in!` creates the private `join-*` directory.
  - `Signal.catch!` and `Signal.poll!` handle SIGINT and SIGTERM.

### New walls and workarounds

20. **`accept!` with `After(Duration.zero)` never accepts.** It returns `TcpErr(TimedOut)` even when a connection is already queued. A probe confirmed this: the zero wait timed out, and a 1 ms wait accepted the same pending connection. The loop uses a 1 ms minimum wait. This contrasts with `Child.read!(Duration.zero)`, which is documented to return a ready chunk.
21. **`Path.set_permissions!` only accepts regular files.** Its doc says "on a regular-file target", so it cannot make the state directory 0700. I spawn `chmod 700 <dir>` instead.
22. **`Child.kill!` cannot choose a signal.** The doc says only "ask the operating system to kill the child". For the reference's graceful SIGTERM, I spawn `kill -TERM <pid>` using `Child.pid`, poll for up to 3 s, then call `kill!`/`close!`.
23. **Caught signals interrupt later effects until acknowledged.** After a caught signal, blocking effects return `Interrupted` until `Signal.poll!` acknowledges it. Cleanup therefore polls first; otherwise the `kill`/`sleep` cleanup steps would themselves be interrupted. `Signal.catch!` needs a `System.Unix` witness from `System.target!()`, and Windows has none. TSNET fails startup on Windows, which also has no Unix LocalAPI socket.
24. **No TLS on raw streams. This is why service auth is rejected.**
    - `Tcp` and `UnixSocket` have no TLS. `Http.send!` is request/response only, and `send_streaming!` gives a read-only body.
    - `Http.SendOptions` is `{ max_redirects }` and nothing else: there is no proxy or transport hook.
    - So `wss://` is impossible (wall 3), and REST cannot be routed through the child's `ts-dial` either.
    - The contract requires an HTTPS Mattermost for `EXPECT_MM_DEVICE`. "Verify via WhoIs, then connect directly over `ws://`" would not bind the check to the connection, so it is not offered.
25. **roc-mcp-sdk 0.0.3 `StreamableHttp` is a stub.** Its effectful functions crash with "not implemented in this release". The Streamable HTTP server is therefore hand-rolled in `src/Remote.roc`: HTTP/1.1 head parsing, Content-Length and chunked bodies (Serve's proxy forwards HTTP/2 bodies chunked), JSON responses, a GET event stream, and DELETE.
26. **No concurrency for the HTTP server.**
    - Each accepted request is served to completion inside the poll loop, one request per connection, with a 5 s I/O timeout.
    - Event streams stay open in their session and are written synchronously, with a 2 s timeout; a stalled stream is dropped.
    - Identity is checked per request, so a slow WhoIs or Mattermost call delays other remote callers, just as it already delayed stdio.
27. **Type inference across tag-wrapped resources.** A session list holding `[NoStream, Open(Tcp.Connection)]` inside a tag in the loop state could not be inferred. Mapping it in two places gave "two different, incompatible map methods", and calling `write_bytes!` gave "type never resolved". Small annotated helpers (`RemoteSession`, `push_event!`, `session_views`, `attach_stream`) fixed both.
28. **`Env.dict!` returns `OsStr` pairs.** Unknown-name detection needs every `MATTERMOST_TSNET_*` name, so the server reads `Env.dict!` and converts with `OsStr.display`. A non-UTF-8 name or value becomes lossy text and then fails validation, as an unknown name or an invalid value.
29. **Real tailscale 1.104.5 refuses `serve reset` on a never-joined node.** It fails with `netMap is nil` (exit 1); LocalAPI `GET /localapi/v0/serve-config` returns `null` on the same node. The reference's "reset before up, any failure fatal" step would fail on a first start. Roc tolerates the failure only when LocalAPI reports no saved Serve config, and otherwise fails closed. This is not a Roc wall, but it was found by testing against the real binary.

### Tests added

- **`roc test src/main.roc`: 245 passed, 0 failed.** That is the original 116, unchanged, plus 129 new tests covering:
  - the config table: every fail-fast case, unset vs. empty, unknown and mis-cased names, and key non-echo
  - the ALLOW grammar and matching
  - WhoIs decoding
  - IP literals
  - netmap resolution and service checks
  - HTTP and LocalAPI framing
  - Streamable HTTP routing accept/refuse with fake identities
- **`python3 tests/e2e_tsnet.py`: 10 passed.** It runs the real binary with a fake `tailscaled` (LocalAPI over a Unix socket) and a fake `tailscale` CLI. It includes a byte-identical stdio comparison against the pre-feature build.
- **`tests/mcp_sdk_http_client.py`** passes under the official MCP Python SDK 2.3.0 Streamable HTTP client.
- **Mutation checks.**
  - Dropping session ownership from `route` fails a pure test.
  - Skipping ALLOW at runtime fails the e2e authentication scenario.

### What Roc would need for full parity

1. **TLS over `Tcp` and `UnixSocket` connections.** That means exposing the rustls already linked for `Http`. It unlocks `wss://`, and with it `EXPECT_MM_DEVICE` routed through the child's `ts-dial` the way the reference does it.
2. **A proxy or custom-transport option for `Http.send!`**, so REST calls can use the same pinned tunnel.
3. **Concurrency** (see the first list), so remote clients are not serialized behind each other and behind Mattermost calls.
4. **A zero-wait `accept!` that returns a pending connection.**
5. **Directory permissions in `Path.set_permissions!`, and a signal choice for `Child.kill!`.**
