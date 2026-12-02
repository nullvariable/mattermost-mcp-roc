# Optional Tailscale identity authentication (Roc port)

This is the Roc implementation of the optional Tailscale identity feature whose
contract is locked by the TypeScript reference
(`janus-public` branch `tsnet-auth-2026-12-02`, `docs/tailscale-auth.md`, with
`mattermost-channel/tailscale-auth.ts` and `tailscale-runtime.ts`). This file
covers what Roc implements, what it rejects and why, and how to deploy the part
that is implemented. Platform evidence is collected in
[PORT-NOTES.md](../PORT-NOTES.md#addendum-tailscale-identity-authentication).

## Status

| Part of the contract | Roc port | Why |
| --- | --- | --- |
| `MATTERMOST_TSNET_*` config contract | **Implemented in full** | Pure code (`src/Tsnet.roc`). |
| Client auth: `LISTEN` + `ALLOW` (remote MCP over tailnet HTTPS, WhoIs per request) | **Implemented** | basic-cli 0.28.1 has `Tcp.listen!`/`accept!` and `UnixSocket.connect!`. The brief assumed it had neither. |
| Service auth: `EXPECT_MM_DEVICE` | **Validated, then rejected at startup** with "not supported on this platform" | The contract needs an HTTPS Mattermost. This port cannot open `wss://` because basic-cli has no TLS for raw sockets. |

With no `MATTERMOST_TSNET_*` variable set, nothing in this feature runs: no
child, no LocalAPI call, no listener, no signal handler. The stdio
`initialize` + `tools/list` output is byte-identical to the pre-feature build
(checked by `tests/e2e_tsnet.py` against a baseline binary).

## The contract (summary)

The locked contract is the reference's `docs/tailscale-auth.md`; this is a
summary, not a restatement.

- Values come from the environment or the state-dir `.env`; the process
  environment wins.
- Every value is trimmed. **Unset and empty differ**: an explicitly empty
  (or whitespace-only) variable fails startup.
- Unknown `MATTERMOST_TSNET_*` names fail startup. Names are case-sensitive.
- A nonempty TSNET configuration must enable `LISTEN` or `EXPECT_MM_DEVICE`.
- Errors never echo the auth key, or any other value.

| Variable | Roc behaviour |
| --- | --- |
| `MATTERMOST_TSNET_AUTHKEY` | Required for either half. Must start with `tskey-`. Written to a 0600 file in a private temp dir, passed as `--auth-key=file:…`, and deleted after `up`, including when `up` fails. Never in argv or logs. |
| `MATTERMOST_TSNET_LISTEN` | `:<port>`, 1–65535, decimal only. No host and no URL. Enables the remote endpoint. |
| `MATTERMOST_TSNET_ALLOW` | Required and nonempty with `LISTEN`; an error without it. Comma-separated OR rules: `user:<login>`, `tag:<tag>`, `device:<hostname>`, `*`. |
| `MATTERMOST_TSNET_HOSTNAME` | Default `mattermost-mcp-<first 8 bytes of MATTERMOST_CHANNEL_ID>`. Must be letters/digits/hyphens with alphanumeric ends, and no dots. |
| `MATTERMOST_TSNET_STATE_DIR` | Default `<MATTERMOST_STATE_DIR>/tsnet`. A relative path resolves against the working directory. |
| `MATTERMOST_TSNET_EXPECT_MM_DEVICE` | Validated as a hostname (case-insensitive, one terminal dot ignored), then **rejected**. See below. |
| `MATTERMOST_TSNET_CONTROL_URL` | `http(s)://host…`. No credentials and no fragment. Passed to `up --login-server`. |

ALLOW semantics match the reference:

- User rules are exact and case-sensitive `UserProfile.LoginName`, and match **untagged nodes only**.
- Tag rules are the whole rule (`tag:agents`) as an exact `Node.Tags` entry. `tag:tag:x` is invalid.
- Device rules compare the normalized `Node.Hostinfo.Hostname`.
- `*` means any successfully identified device.
- Empty entries (including a trailing comma) and any other syntax fail.

A WhoIs answer must carry a nonempty `Node.StableID` and hostname, and `Tags`,
if present, must be an array of strings (`null` is malformed, as in the
reference). Any failure denies and logs one fixed line, even for `*`. A failure
here means an error, a 404/unknown address, malformed JSON, a timeout, or a
missing or listed `X-Forwarded-For`.

### Deliberate small differences in validation

- **Stricter control URLs.** URLs are hand-parsed because there is no URL parser available to a pure module. Any `@` in the authority is refused, including an empty userinfo that WHATWG `new URL` would accept. Forms that WHATWG tolerates without `//`, such as `http:host`, are refused too.
- **No IPv6 zone ids.** The literal-IP check (node's `isIP`) is hand-rolled, and zone ids like `fe80::1%eth0` are refused. Serve never forwards them.
- **The unknown-variable error names the variable.** It shows the name, never the value. The reference's message is generic.

## Client auth (`LISTEN`): what Roc implements

The mechanism is the reference's: a child `tailscaled` in userspace networking
mode plus the matching `tailscale` CLI. The pieces are `src/Tailnet.roc` (child
lifecycle and LocalAPI), `src/Remote.roc` (pure HTTP/1.1 and Streamable HTTP
routing), and the `main.roc` loop.

1. **State dir.**
   - The state dir is created, canonicalized and set to 0700 using `chmod 700`, because `Path.set_permissions!` only accepts regular files.
   - `owner.lock` is created as a directory, and the create fails if it exists. That refuses shared and stale state.
2. **Child.** It starts with exactly the reference's flags:

   ```text
   tailscaled --tun=userspace-networking \
     --state=<state-dir>/tailscaled.state --statedir=<state-dir> \
     --socket=<state-dir>/tailscaled.sock --port=0 --no-logs-no-support
   ```

   - The environment is cleared down to `PATH`, `HOME=<state-dir>` and `XDG_CACHE_HOME=<state-dir>`, so no Mattermost credentials are passed.
   - stdio is discarded.
3. **Readiness.** LocalAPI `/localapi/v0/status` is polled over the Unix socket up to 100 × 100 ms. Startup aborts if the child exits during this wait.
4. **`serve reset`** runs before `up`. Against real tailscale 1.104.5, `serve reset` on a node that has never joined fails with `netMap is nil`. Roc accepts that failure only when LocalAPI `GET /localapi/v0/serve-config` returns `null` or `{}`, meaning there are no saved routes to clear. Otherwise startup fails closed. See [the finding below](#finding-for-the-reference-serve-reset-on-a-fresh-node).
5. **`up`** runs as `tailscale --socket=<sock> up --auth-key=file:<key> --hostname=<name> --accept-dns=false --timeout=30s [--login-server=<url>]`.
   - Every CLI call has a 35 s `Cmd.timeout` and discarded output.
   - A failure produces one sanitized message.
6. **Mattermost.** After Mattermost startup succeeds (`GET /users/me`):
   - A `127.0.0.1:0` listener is bound.
   - `tailscale serve --bg --https=<LISTEN port> http://127.0.0.1:<backend>` is run. A Serve failure is fatal, and there is no fallback listener.
7. **Per request.** The poll loop accepts pending connections and then:
   - Reads `X-Forwarded-For`. It must be exactly one literal IP.
   - Runs WhoIs on that address through this child's LocalAPI and applies ALLOW. This happens before routing.
   - Checks the path (`/mcp`, else 404), refuses an `Origin` header (403), and applies session ownership, method checks and caps.
   - Reads the body only for authenticated `POST`s. The limit is 1 MiB, Content-Length or chunked (413 over the limit).
8. **Sessions.**
   - `initialize` creates a session id from 128 OS-random bits, bound to the caller's `Node.StableID`.
   - A session id presented from another device, or from a device that now has a different stable id, gets 404.
   - Requests without a session (other than `initialize`) get 400. There are at most 128 sessions (503). `DELETE` ends a session.
9. **Notifications.**
   - `GET /mcp` with `Accept: text/event-stream` opens the session's event stream. A second one gets 409.
   - Inbound Mattermost posts and permission verdicts go to stdio **and** to every open stream as `event: message` SSE frames.
   - A stream whose write fails or stalls for 2 s is dropped.
10. **Shared handlers.** Stdio and remote sessions share the tool handlers, configured channel, instructions, typing state and permission relay.
11. **Lifecycle.**
    - SIGINT/SIGTERM are caught only when TSNET is configured. They end the loop, which then sends the child SIGTERM, waits up to 3 s, kills it if needed, and removes `owner.lock`.
    - If the child exits unexpectedly, the bridge logs it and exits 1. It never falls back to unauthenticated serving.
    - If startup fails after the lock is taken, the child and lock are cleaned up the same way.
12. **stdin EOF.** With `LISTEN` enabled, stdin EOF no longer exits. The server keeps serving remote clients until signalled. Without `LISTEN` it exits on EOF as before.

### Differences from the TypeScript endpoint

- **WhoIs goes straight to LocalAPI.** `UnixSocket.connect!` speaks HTTP/1.0 to `local-tailscaled.sock`, which avoids parsing `tailscale whois --json` CLI output. This is the same path the reference takes.
- **POST answers are a single JSON body, never an SSE stream.** Streamable HTTP allows either. Server-initiated messages use the GET stream.
- **One request per connection** (`Connection: close`), except event streams. Serve's proxy handles this transparently.
- **Single-threaded.** basic-cli has no concurrency, so a request is served to completion inside the poll loop, as stdio tool calls already were. A slow client can hold the loop for at most its 5 s I/O timeout. A long Mattermost call delays other remote requests in the same way.
- **No SSE keep-alive comments**, and no `MCP-Protocol-Version` header checks. The protocol version is negotiated in `initialize`.
- **Identity is checked once per event stream, when it opens**, the same as the reference. Revoking a device's access affects its next request, not an already-open stream.

The forwarded-address trust boundary is the reference's:

- Serve overwrites `X-Forwarded-For`.
- The backend binds 127.0.0.1 only.
- Loopback is **not** a boundary against other local users or processes, which can forge the header or reach LocalAPI and the state dir.

Run this in a dedicated container or network namespace, or on a trusted host,
and never proxy the backend port elsewhere.

## Service auth (`EXPECT_MM_DEVICE`): rejected, and why

The variable is fully validated: it is trimmed, must not be empty, must be a
valid hostname, and requires `AUTHKEY`. Then startup fails, before any child
starts, with:

> MATTERMOST_TSNET_EXPECT_MM_DEVICE is not supported on this platform
> (Roc/basic-cli): service authentication requires an HTTPS MATTERMOST_URL, and
> this port cannot open wss:// because basic-cli has no TLS for raw sockets. …

**Platform evidence** (basic-cli 0.28.1, read from the platform source in the package cache):

- **The contract requires HTTPS.** Service authentication requires an HTTPS `MATTERMOST_URL`, "retaining normal CA and hostname validation". An HTTPS Mattermost means the websocket is `wss://`.
- **No TLS on raw sockets.** `Tcp.connect!` and `UnixSocket.connect!` return plain byte streams, and neither module has a TLS option. TLS exists only inside `Http`.
- **`Http` cannot carry the websocket or be redirected.**
  - `Http.send!` is request/response only, and `Http.send_streaming!` gives a read-only body stream. Neither can carry a bidirectional websocket after an Upgrade.
  - `Http.SendOptions` has only `max_redirects`, with no proxy, connector or transport hook. So even the REST calls cannot be pointed at the child's `ts-dial` or a loopback CONNECT proxy.
- **The port is `ws://` only for this reason.** That predates this feature (PORT-NOTES wall 3), and `Ws.endpoint` rejects `https://` URLs.

The brief anticipated a weaker model: verify the Mattermost device through the
child's WhoIs, then connect normally without routing through the child. That
model is not offered, for two reasons:

- **It cannot satisfy the contract.** That model still needs an HTTPS Mattermost URL, which this port cannot speak.
- **On plain `ws://`/`http://` it would protect nothing.** A WhoIs check on the address resolved from the child's netmap, followed by a separate connection that ambient DNS resolves to the hostname, is exactly the "check one DNS answer, send the bot token to another" gap the contract's pinned proxy exists to close. A check that doesn't bind the connection would be security theater, so the fail-fast rejection is the honest outcome.

**What is already in place.** The pure service-side logic is ported and tested
in `src/Tsnet.roc`, even though nothing calls it at runtime:

- `resolve_peer` resolves against the child's netmap only, with no ambient DNS, using an exact IP, a full MagicDNS name or an unambiguous short name.
- `verify_service` checks the exact normalized hostname, then the pinned stable id.

**What Roc would need for parity:**

1. **TLS over an arbitrary byte stream** in basic-cli. Exposing the rustls already linked for `Http` on `Tcp` connections is enough for `wss://`. On `UnixSocket` connections it would also allow TLS inside the child's `ts-dial` tunnel.
2. **An HTTP client that can run over a supplied stream, or proxy support in `Http.send!`**, so REST calls can go through the child too.

With 1 and 2, Roc could match the reference's model rather than the weaker one.
That model resolves the peer in the netmap, pins its IP and StableID, and does a
`ts-dial` upgrade over `UnixSocket` with WhoIs before and after each dial. Every
needed piece except TLS was verified here: LocalAPI over `UnixSocket`, and the
101-upgrade framing that `Ws.roc` already handles.

## Platform scope

The feature targets Linux and macOS, the Unix family. On Windows, setting any
`MATTERMOST_TSNET_*` variable fails startup, because the LocalAPI is a Unix
socket. This was exercised on Linux (WSL2) only.

## Deployment sketch (`LISTEN`)

Prerequisites:

- Matching, supported `tailscale` and `tailscaled` binaries on `PATH`. Development used 1.104.5.
- Tailnet HTTPS certificates enabled.
- ACLs that let the intended callers reach the node's HTTPS port.
- An **ephemeral** enrollment key, kept in deployment secret storage.
- A unique state directory per server process.
- A private container or a trusted host.

```sh
export MATTERMOST_URL=http://mattermost.example.internal:8065   # http:// only in this port
export MATTERMOST_BOT_TOKEN=<bot-token>
export MATTERMOST_CHANNEL_ID=<channel-id>
export MATTERMOST_TSNET_AUTHKEY=tskey-auth-PLACEHOLDER
export MATTERMOST_TSNET_LISTEN=:8443
export MATTERMOST_TSNET_ALLOW='tag:agents,device:workstation'
export MATTERMOST_TSNET_HOSTNAME=mattermost-mcp
./mattermost-mcp-roc
```

- Clients connect to `https://<node MagicDNS name>:8443/mcp` using Streamable HTTP. Stdio stays available. Under a supervisor with stdin at EOF, the process keeps running for remote clients.
- Stop it with SIGTERM or SIGINT so the child is terminated and the lock released. A supervisor should also kill the whole process group on a forced stop.
- After a SIGKILL or a crash, check that no `tailscaled --statedir=<dir>` is still running before removing a stale `owner.lock` or any leftover `join-*` directory.
- Persisted state resumes the node identity on restart. Do not share it between processes.
- Do not add `MATTERMOST_TSNET_EXPECT_MM_DEVICE`: this port refuses to start with it.

## Validation

| Check | Result |
| --- | --- |
| `roc test src/main.roc` | 245 passed, 0 failed (116 pre-existing, unchanged, + 129 new: config table, ALLOW grammar, WhoIs decoding, IP literals, routing accept/refuse with fake identities, HTTP framing, service checks) |
| `python3 tests/e2e.py ./mattermost-mcp-roc` | 21 passed, 0 failed (unchanged) |
| `python3 tests/e2e_tsnet.py ./mattermost-mcp-roc [baseline]` | 10 passed, 0 failed |
| `tests/mcp_sdk_http_client.py` (official MCP Python SDK 2.3.0 Streamable HTTP client) | Passed: initialize, tools/list, tools/call, and `notifications/claude/channel` over the GET stream |

`tests/e2e_tsnet.py` runs the real binary with fake `tailscaled`/`tailscale`
executables (`tests/fake_tailscaled.py`, `tests/fake_tailscale.py`). It covers:

- **Fail-fast config.** Config errors exit 1 without starting a child and without echoing the key, including a `.env`-supplied empty value.
- **Service auth.** `EXPECT_MM_DEVICE` is rejected after validation.
- **Child startup.** The exact child argv, an exec environment of exactly PATH/HOME/XDG_CACHE_HOME, a 0600 key file in a 0700 dir that is removed after `up`, the key never in argv, and CLI order `serve reset`, then `up`, then `serve --bg`.
- **Request authentication.**
  - Denial of a missing source, a listed source, a hostname, an unknown address, malformed WhoIs and a disallowed identity.
  - 404 for other paths, 403 for `Origin`.
  - Session theft from another allowed device gets 404, and so does a replacement device behind the same IP. A revoked tag is denied on the next request.
  - `DELETE`, and IPv6 address encoding.
- **Notifications.** Fan-out to SSE and stdio, and 409 for a second stream.
- **Lifecycle.**
  - stdin EOF keeps serving.
  - Child death exits 1.
  - Stale lock, `up` failure and Serve failure all clean up.
  - A refused fresh-node `serve reset` is tolerated only with no saved config.
  - SIGTERM reaches the child.
- **Unchanged default.** Byte-identical stdio against the pre-feature build.

Two mutation checks confirmed that these tests detect real breakage:

- Dropping the session-ownership check fails a pure test.
- Skipping ALLOW at runtime fails the e2e authentication scenario.

**Real-binary smoke test** (tailscale/tailscaled 1.104.5, `CONTROL_URL` pointed
at a closed local port so nothing left the machine):

- The Roc LocalAPI client reached readiness against the real daemon.
- The fresh-node `serve reset` path ran.
- `up` ran and timed out after about 28.6 s. The bridge exited 1 with the sanitized message, left no `join-*` directory and no `owner.lock`, and left no `tailscaled` process.
- Real WhoIs for an unknown address returns `404 no match for IP:port`, which the fake mirrors.

**Not exercised:**

- Live enrollment, certificate issuance, ACL enforcement.
- Serve's real `X-Forwarded-For` overwrite.
- A real remote client through Serve.

A real deployment still needs the smoke test the reference lists:

- An allowed caller can initialize, list all five tools and receive notifications.
- A disallowed device and a spoofed header cannot attach.
- After a restart with saved state, everything still works.
- After the process stops, the child and listeners are gone.

## Finding for the reference: `serve reset` on a fresh node

The reference runs `tailscale --socket=<sock> serve reset` before `up` and
treats any failure as fatal. With tailscale 1.104.5, a never-joined
userspace-networking node answers `serve reset` with
`sending serve config: updating config: netMap is nil` (exit 1).

That was reproduced here with the reference's exact daemon flags. LocalAPI
`GET /localapi/v0/serve-config` on the same node returns `null`. So on a first
start with an empty state directory, the reference's startup should fail at this
step. Its own tests use fake executables and would not catch it.

This was inferred from the reference's code order plus the real CLI behaviour;
the TypeScript runtime itself was not run against the real daemon here. The Roc
port handles it as described in step 4 above.
