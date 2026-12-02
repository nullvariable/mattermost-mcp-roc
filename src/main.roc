app [main!] {
	pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
	mcp: "https://github.com/Karakatiza666/roc-mcp-sdk/releases/download/0.0.3/EdXXAsG8NbSKd8b92V5wg1MiMZAKBzf98Ua1jzJrwfED.tar.zst",
}

## mattermost-channel MCP server: the effectful shell.
##
## basic-cli has no threads, async or select, so everything runs in one poll
## loop: read stdin (through a `cat` child, because Stdin has no timeout
## read), read the websocket (Tcp reads take a timeout), then advance the
## timers. The resilience logic is the pure Client state machine; this file
## executes its commands and runs the inbound pipeline and the MCP tools.
##
## With MATTERMOST_TSNET_LISTEN the same loop also accepts remote MCP clients
## from a loopback listener that a child tailscaled's Serve proxies to; each
## request is authenticated through WhoIs (see docs/tailscale-auth.md).

import pf.Stdout
import pf.Stderr
import pf.Env
import pf.Path
import pf.File
import pf.Cmd
import pf.Tcp
import pf.Duration
import pf.Monotonic
import pf.Random
import pf.OsStr
import pf.Signal
import pf.Sleep
import pf.System
import J
import Inbound
import Access
import Ws
import Client
import ClientTest
import Typing
import Mcp
import Mm
import Tsnet
import Remote
import Tailnet

log! : Str => {}
log! = |msg| {
	_ = Stderr.line!("[mattermost-channel] ${msg}")
	{}
}

emit! : Str => {}
emit! = |line| {
	_ = Stdout.line!(line)
	{}
}

## How long each poll waits on stdin and on the socket. Together they bound
## timer resolution (~50ms) and idle CPU.
poll_ms : U64
poll_ms = 25

dedup_keep : U64
dedup_keep = 500

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

## Real env vars win over the state-dir `.env` overlay.
env_lookup! : List((Str, Str)), Str => Str
env_lookup! = |overlay, name|
	match Env.var_str!(OsStr.from_str(name)) {
		Ok(value) => value
		Err(_) =>
			match overlay.find_first(|(k, _)| k == name) {
				Ok((_, value)) => value
				Err(_) => ""
			}
	}

load_config! = || {
	home = Env.var_str!("HOME") ?? "."
	state_dir = match Env.var_str!("MATTERMOST_STATE_DIR") {
		Ok(dir) => dir
		Err(_) => "${home}/.claude/channels/mattermost"
	}
	overlay = match Path.read_utf8!(Path.utf8("${state_dir}/.env")) {
		Ok(text) => Inbound.parse_env_file(text)
		Err(_) => []
	}
	url = Ws.trim_trailing_slashes(env_lookup!(overlay, "MATTERMOST_URL"))
	token = env_lookup!(overlay, "MATTERMOST_BOT_TOKEN")
	channel_id = env_lookup!(overlay, "MATTERMOST_CHANNEL_ID")
	if url.is_empty() or token.is_empty() or channel_id.is_empty() {
		return Err("Missing required config. Set MATTERMOST_URL, MATTERMOST_BOT_TOKEN, and MATTERMOST_CHANNEL_ID in environment or in ${state_dir}/.env")
	}
	tsnet = Tsnet.parse_config(tsnet_env!(overlay), state_dir, channel_id)?
	match tsnet {
		Enabled(tc) if tc.expected_device != Off => return Err(service_auth_unsupported)
		_ => {}
	}
	endpoint = match Ws.endpoint(url) {
		Ok(ep) => ep
		Err(TlsUnsupported) => return Err("MATTERMOST_URL ${url}: wss:// is not supported yet — the Roc ecosystem lacks a TLS client for raw sockets (basic-cli Tcp is plain TCP). Use an http:// Mattermost URL.")
		Err(BadUrl(u)) => return Err("MATTERMOST_URL must start with http:// (got ${u})")
	}
	ping_spec = env_lookup!(overlay, "MATTERMOST_PING_INTERVAL_MS").trim()
	ping_interval_ms =
		if ping_spec.is_empty() {
			30_000
		} else {
			match I64.from_str(ping_spec) {
				Ok(n) => if n <= 0 0 else n.to_u64_wrap()
				Err(_) => 30_000
			}
		}
	Ok({
		url,
		token,
		channel_id,
		state_dir,
		endpoint,
		ping_interval_ms,
		allow_system: Inbound.parse_system_allowlist(env_lookup!(overlay, "MATTERMOST_ALLOW_SYSTEM_EVENTS")),
		inbound_prefix: env_lookup!(overlay, "MATTERMOST_INBOUND_PREFIX"),
		last_seen_path: "${state_dir}/last-seen-${channel_id}.json",
		dedup_dir: "/tmp/mm-channel-dedup-${channel_id}",
		tsnet,
	})
}

## Every defined MATTERMOST_TSNET_* variable: process env first, then names
## only the state-dir .env defines (process wins). Empty values are kept so
## the contract can tell explicitly-empty from unset.
tsnet_env! : List((Str, Str)) => List((Str, Str))
tsnet_env! = |overlay| {
	process = Env.dict!().map(|(k, v)| (k.display(), v.display())).keep_if(|(k, _)| k.starts_with(Tsnet.prefix))
	from_file = overlay.keep_if(|(k, _)| k.starts_with(Tsnet.prefix) and !process.any(|(p, _)| p == k))
	process.concat(from_file)
}

service_auth_unsupported : Str
service_auth_unsupported = "MATTERMOST_TSNET_EXPECT_MM_DEVICE is not supported on this platform (Roc/basic-cli): service authentication requires an HTTPS MATTERMOST_URL, and this port cannot open wss:// because basic-cli has no TLS for raw sockets. Refusing to start rather than connect to an unverified Mattermost. See docs/tailscale-auth.md."

# ---------------------------------------------------------------------------
# Entry point and poll loop
# ---------------------------------------------------------------------------

main! = |_args|
	match run!() {
		Ok({}) => Ok({})
		Err(msg) => {
			_ = Stderr.line!(msg)
			Err(Exit(1))
		}
	}

run! = || {
	cfg = load_config!()?
	node = match cfg.tsnet {
		Disabled => NoNode
		Enabled(tc) => {
			catch_signals!()?
			Node(Tailnet.start!(tc) ? |e| "[tsnet] ${e}")
		}
	}
	outcome = serve!(cfg, node)
	match node {
		Node(n) => {
			# acknowledge a pending signal so cleanup effects are not interrupted
			_ = Signal.poll!()
			Tailnet.close!(n)
		}
		NoNode => {}
	}
	outcome
}

## Only with TSNET enabled: SIGINT/SIGTERM stop the loop so the child node
## is terminated and the state lock released.
catch_signals! = || {
	unix = match System.target!().os() {
		Linux(linux) => linux.unix()
		MacOS(mac) => mac.unix()
		Windows(_) => return Err("[tsnet] MATTERMOST_TSNET_* is not supported on Windows (it needs a Unix LocalAPI socket)")
	}
	Signal.catch!([Interrupt, Terminate(unix)]) ? |_| "[tsnet] cannot install signal handlers"
	Ok({})
}

## Bind the loopback backend and publish it with `tailscale serve`. Runs
## after Mattermost startup succeeded, as in the reference.
start_remote! = |cfg, node|
	match (cfg.tsnet, node) {
		(Enabled(tc), Node(n)) =>
			match tc.listen {
				Port(https_port) => {
					listener = Tcp.listen!("127.0.0.1", 0, Duration.seconds(5)) ? |_| "[tsnet] cannot bind the loopback MCP backend"
					backend = listener.local_port!() ? |_| "[tsnet] cannot read the loopback backend port"
					Tailnet.serve!(n, https_port, backend) ? |e| "[tsnet] ${e}"
					log!("[tsnet] remote MCP served on tailnet HTTPS port ${https_port.to_str()} at /mcp")
					Ok(Listening({ node: n, listener, allow: tc.allow, sessions: [] }))
				}
				Off => Ok(NoRemote)
			}
		_ => Ok(NoRemote)
	}

serve! = |cfg, node| {
	mm = { url: cfg.url, token: cfg.token }
	access = match Path.read_utf8!(Path.utf8("${cfg.state_dir}/access.json")) {
		Ok(text) => Access.parse(text)
		Err(_) => Access.open
	}
	_ = Path.create_all!(Path.utf8(cfg.dedup_dir))
	stdin = Cmd.new("cat").stdin(Inherit).stdout(Pipe).spawn!() ? |e| "cannot read stdin through cat: ${Str.inspect(e)}"
	bot_user_id = Mm.get_bot_user_id!(mm)?
	remote = start_remote!(cfg, node)?
	seed = Random.seed_u64!() ?? 0x2545F4914F6CDD1D
	client = Client.new({
		token: cfg.token,
		channel_id: cfg.channel_id,
		bot_user_id,
		ping_interval_ms: cfg.ping_interval_ms,
		reconnect_delay_ms: 1000,
		has_state_file: Bool.True,
	})
	st0 = {
		cfg,
		mm,
		bot_user_id,
		access,
		client,
		ws: NoSocket,
		seed,
		typing: Typing.empty,
		team_id: "",
		backfill_due: Bool.False,
		stdin_buf: [],
		start: Monotonic.now!(),
		node,
		remote,
		stdin_open: Bool.True,
	}
	var $st = dispatch!(st0, Start)
	var $running = Bool.True
	var $child_died = Bool.False
	while $running {
		# 1. MCP requests from the client
		wait = match $st.ws {
			NoSocket => poll_ms * 2
			Socket(_) => poll_ms
		}
		if $st.stdin_open {
			match stdin.read!(Duration.millis(wait)) {
				Ok(Stdout(bytes)) => {
					$st = read_lines!($st, bytes)
				}
				Ok(Stderr(_)) => {}
				Err(CmdErr(IOErr(TimedOut))) => {}
				Err(EndOfInput) =>
					match $st.remote {
						# remote clients keep the bridge useful without a stdio client
						Listening(_) => {
							log!("stdin closed; still serving remote MCP clients")
							$st = { ..$st, stdin_open: Bool.False }
						}
						NoRemote => {
							log!("stdin closed; exiting")
							$running = Bool.False
						}
					}
				Err(Interrupted) => {
					log!("interrupted; exiting")
					$running = Bool.False
				}
				Err(other) => {
					log!("stdin read failed: ${Str.inspect(other)}; exiting")
					$running = Bool.False
				}
			}
		}
		# 1b. remote MCP clients; once stdin is closed the accept wait paces the loop
		$st = poll_remote!($st, if $st.stdin_open 0 else wait)
		# 2. websocket frames
		$st = poll_ws!($st)
		# 3. a backfill requested on (re)connect runs after one socket poll, so
		#    posts that are already on the wire are held behind it (live-hold)
		if $st.backfill_due {
			$st = run_backfill!($st)
		}
		# 4. timers: keepalive, reconnect, typing
		now = now_ms!($st)
		$st = dispatch!($st, Tick(now))
		(typing, due) = Typing.tick($st.typing, now)
		$st = { ..$st, typing }
		for channel_id in due {
			Mm.send_typing!($st.mm, $st.bot_user_id, channel_id)
		}
		# 5. tailnet supervision: never fall back to unauthenticated serving
		match $st.node {
			Node(n) => {
				if !Tailnet.alive!(n) {
					log!("[tsnet] child tailscaled exited; terminating bridge")
					$child_died = Bool.True
					$running = Bool.False
				}
				if !Signal.poll!().is_empty() {
					log!("[tsnet] signal received; shutting down")
					$running = Bool.False
				}
			}
			NoNode => {}
		}
	}
	if $child_died Err("[tsnet] child tailscaled exited unexpectedly") else Ok({})
}

now_ms! = |st| Monotonic.now!().since(st.start).to_millis()

## Feed one event to the Client and execute every command that follows,
## including commands triggered by the events those commands produce.
dispatch! = |st, event| {
	var $st = st
	var $queue = [event]
	while !$queue.is_empty() {
		ev = $queue.first() ?? Tick(0)
		$queue = $queue.drop_first(1)
		(client, cmds) = Client.step($st.client, ev)
		$st = { ..$st, client }
		for cmd in cmds {
			(next, more) = exec!($st, cmd)
			$st = next
			$queue = $queue.concat(more)
		}
	}
	$st
}

exec! = |st, cmd|
	match cmd {
		OpenSocket(id) => open_socket!(st, id)
		CloseSocket(id) =>
			match st.ws {
				Socket(sock) if sock.id == id => {
					(st1, _) = send_frame!(st, sock.conn, Ws.op_close, [])
					({ ..st1, ws: NoSocket }, [])
				}
				_ => (st, [])
			}
		SendWs(id, text) =>
			match st.ws {
				Socket(sock) if sock.id == id => {
					(st1, ok) = send_frame!(st, sock.conn, Ws.op_text, text.to_utf8())
					# a failed send surfaces as an unanswered ping on the next tick
					if !ok log!("websocket send failed")
					(st1, [])
				}
				_ => (st, [])
			}
		FetchBackfill => ({ ..st, backfill_due: Bool.True }, [])
		ResolveNames(ids) => (st, [NamesResolved(Mm.resolve_usernames!(st.mm, ids))])
		Deliver(post, sender_name) => {
			save_last_seen!(st, post)
			(inbound!(st, post, sender_name), [])
		}
		RecordPosition(post) => {
			save_last_seen!(st, post)
			(st, [])
		}
		Connected => {
			log!("Connected to ${st.cfg.url}")
			log!("inbound mode: notifications/claude/channel")
			if !st.cfg.inbound_prefix.trim().is_empty() {
				log!("inbound prefix active: ${J.encode(J.string(st.cfg.inbound_prefix))}")
			}
			(st, [])
		}
		Disconnected => {
			log!("Disconnected, will reconnect...")
			(st, [])
		}
		Log(msg) => {
			log!(msg)
			(st, [])
		}
	}

# ---------------------------------------------------------------------------
# Websocket I/O
# ---------------------------------------------------------------------------

open_socket! = |st, id| {
	ep = st.cfg.endpoint
	(key, seed) = Ws.rand_bytes(st.seed, 16)
	st1 = { ..st, seed }
	match Tcp.connect!(ep.host, ep.port, { connect_timeout: Duration.seconds(5), io_timeout: Duration.seconds(5) }) {
		Err(e) => {
			log!("websocket connect to ${ep.host}:${ep.port.to_str()} failed: ${Str.inspect(e)}")
			(st1, [Lost(id, now_ms!(st1))])
		}
		Ok(conn) =>
			match handshake!(conn, Ws.handshake_request(ep, key)) {
				Ok({}) => ({ ..st1, ws: Socket({ id, conn: conn.with_timeout(Duration.millis(poll_ms)), reader: Ws.new_reader }) }, [Opened(id, now_ms!(st1))])
				Err(msg) => {
					log!("websocket handshake failed: ${msg}")
					(st1, [Lost(id, now_ms!(st1))])
				}
			}
	}
}

handshake! = |conn, request| {
	conn.write_utf8!(request) ? |e| "write: ${Str.inspect(e)}"
	status = conn.read_line!() ? |e| "read: ${Str.inspect(e)}"
	if !Ws.is_upgrade_ok(status) {
		return Err("unexpected response: ${status}")
	}
	var $line = status
	while !$line.is_empty() {
		$line = conn.read_line!() ? |e| "read headers: ${Str.inspect(e)}"
	}
	Ok({})
}

## Masked client frame. Returns whether the write succeeded.
send_frame! = |st, conn, opcode, payload| {
	(mask, seed) = Ws.rand_bytes(st.seed, 4)
	ok = match conn.write_bytes!(Ws.encode_frame(opcode, payload, mask)) {
		Ok({}) => Bool.True
		Err(_) => Bool.False
	}
	({ ..st, seed }, ok)
}

poll_ws! = |st|
	match st.ws {
		NoSocket => st
		Socket(sock) =>
			match sock.conn.read_up_to!(65_536) {
				Ok(bytes) => {
					(reader, msgs) = Ws.feed(sock.reader, bytes)
					var $st = { ..st, ws: Socket({ ..sock, reader }) }
					for msg in msgs {
						match msg {
							Text(text) => {
								$st = dispatch!($st, Received(sock.id, Text(text)))
							}
							Ping(payload) => {
								(next, _) = send_frame!($st, sock.conn, Ws.op_pong, payload)
								$st = dispatch!(next, Received(sock.id, Activity))
							}
							Pong => {
								$st = dispatch!($st, Received(sock.id, Activity))
							}
							Binary => {
								$st = dispatch!($st, Received(sock.id, Activity))
							}
							Close => {
								$st = socket_lost!($st, sock.id, "server closed the websocket")
							}
						}
					}
					$st
				}
				Err(TcpErr(TimedOut)) => st
				Err(EndOfInput) => socket_lost!(st, sock.id, "websocket closed by peer")
				Err(e) => socket_lost!(st, sock.id, "websocket read failed: ${Str.inspect(e)}")
			}
	}

socket_lost! = |st, id, why| {
	match st.ws {
		Socket(sock) if sock.id == id => {
			log!(why)
			dispatch!({ ..st, ws: NoSocket }, Lost(id, now_ms!(st)))
		}
		_ => st
	}
}

run_backfill! = |st| {
	last = match Path.read_utf8!(Path.utf8(st.cfg.last_seen_path)) {
		Ok(text) => Client.parse_last_seen(text)
		Err(_) => NoState
	}
	posts = Mm.get_channel_posts!(st.mm, st.cfg.channel_id, 50)
	dispatch!({ ..st, backfill_due: Bool.False }, BackfillFetched(last, posts))
}

# ---------------------------------------------------------------------------
# Persistence and cross-process dedupe
# ---------------------------------------------------------------------------

## Re-reads the file each time so the position never moves backwards, even
## if another process sharing the state dir advanced it.
save_last_seen! = |st, post| {
	path = Path.utf8(st.cfg.last_seen_path)
	current = match Path.read_utf8!(path) {
		Ok(text) => Client.parse_last_seen(text)
		Err(_) => NoState
	}
	match Client.advance_last_seen(current, post) {
		Unchanged => {}
		Write(text) => {
			_ = Path.create_all!(Path.utf8(st.cfg.state_dir))
			match Path.write_utf8!(path, text) {
				Ok({}) => {}
				Err(e) => log!("failed to save last-seen state: ${Str.inspect(e)}")
			}
		}
	}
}

## Atomic claim across processes: an exclusive create (O_EXCL) wins;
## AlreadyExists means another process already took this post.
claim_post! = |dir, post_id| {
	match File.open_writer!(Path.utf8("${dir}/${post_id}"), RequireNew, {}) {
		Ok(_) => {
			prune_dedup_dir!(dir)
			Claimed
		}
		Err(PathErr(AlreadyExists, _)) => AlreadyClaimed
		Err(PathErr(e, _)) => {
			# better to risk a duplicate than to silently drop
			log!("dedup file create failed: ${e.to_str()}")
			Claimed
		}
	}
}

prune_dedup_dir! = |dir| {
	match Path.list!(Path.utf8(dir)) {
		Ok(entries) if entries.len() > dedup_keep => {
			var $aged = []
			for entry in entries {
				match entry.time_modified!() {
					Ok(t) => {
						$aged = $aged.append((t.to_nanos_since_epoch(), entry))
					}
					Err(_) => {}
				}
			}
			sorted = $aged.sort_with(|(a, _), (b, _)| a.order_relative_to(b))
			for (_, old) in sorted.take_first(sorted.len() - Inbound.min_u64(sorted.len(), dedup_keep)) {
				_ = old.delete!()
			}
		}
		_ => {}
	}
}

# ---------------------------------------------------------------------------
# Inbound pipeline (server.ts onPosted, notification path only)
# ---------------------------------------------------------------------------

inbound! = |st, post, sender_name| {
	# system events first, so housekeeping never starts typing or wakes the agent
	if Inbound.is_suppressed_system_post(post.post_type, st.cfg.allow_system) {
		log!("dropping system post ${post.id} (${post.post_type})")
		return st
	}
	if !st.access.is_allowed(post.user_id) {
		return st
	}
	if claim_post!(st.cfg.dedup_dir, post.id) == AlreadyClaimed {
		log!("dedup: post ${post.id} already claimed by another process")
		return st
	}
	(typing, due) = Typing.start(st.typing, post.channel_id, now_ms!(st))
	for channel_id in due {
		Mm.send_typing!(st.mm, st.bot_user_id, channel_id)
	}
	st1 = { ..st, typing }
	match Inbound.parse_permission_verdict(post.message) {
		# a verdict is consumed, not forwarded as chat
		Ok(verdict) => notify!(st1, Mcp.permission_notification(verdict))
		Err(NoMatch) =>
			notify!(st1, Mcp.channel_notification({
				content: Inbound.apply_inbound_prefix(post.message, st.cfg.inbound_prefix),
				channel_id: post.channel_id,
				post_id: post.id,
				user_id: post.user_id,
				username: sender_name,
				ts: Inbound.iso8601(post.create_at),
			}))
	}
}

## Server-initiated messages go to stdio and to every open remote event
## stream. A stream whose write fails or stalls (2 s) is dropped.
notify! = |st, line| {
	emit!(line)
	match st.remote {
		NoRemote => st
		Listening(r) => { ..st, remote: Listening({ ..r, sessions: push_event!(r.sessions, Remote.sse_event(line).to_utf8()) }) }
	}
}

RemoteSession : { id : Str, device_id : Str, stream : [NoStream, Open(Tcp.Connection)] }

push_event! : List(RemoteSession), List(U8) => List(RemoteSession)
push_event! = |sessions, event| {
	var $out = []
	for s in sessions {
		next = match s.stream {
			Open(conn) =>
				match conn.write_bytes!(event) {
					Ok({}) => s
					Err(_) => { ..s, stream: NoStream }
				}
			NoStream => s
		}
		$out = $out.append(next)
	}
	$out
}

session_views : List(RemoteSession) -> List(Remote.Session)
session_views = |sessions|
	sessions.map(|s| {
		has_stream = match s.stream {
			Open(_) => Bool.True
			NoStream => Bool.False
		}
		{ id: s.id, device_id: s.device_id, has_stream }
	})

attach_stream : List(RemoteSession), Str, Tcp.Connection -> List(RemoteSession)
attach_stream = |sessions, sid, conn| sessions.map(|s| if s.id == sid { ..s, stream: Open(conn) } else s)

# ---------------------------------------------------------------------------
# MCP
# ---------------------------------------------------------------------------

read_lines! = |st, bytes| {
	var $buf = st.stdin_buf.concat(bytes)
	var $st = st
	var $go = Bool.True
	while $go {
		match $buf.split_first('\n') {
			Ok({ before, after }) => {
				$buf = after
				line = Str.from_utf8_lossy(before).trim()
				if !line.is_empty() {
					$st = handle_line!($st, line)
				}
			}
			Err(NotFound) => {
				$go = Bool.False
			}
		}
	}
	{ ..$st, stdin_buf: $buf }
}

handle_line! = |st, line| {
	(st1, out) = respond!(st, Mcp.parse_line(line))
	for msg in out {
		emit!(msg)
	}
	st1
}

## One parsed JSON-RPC message -> the messages to send back. Shared by stdio
## and the remote endpoint, so both see the same tools and instructions.
respond! = |st, parsed|
	match parsed {
		ParseError => (st, [Mcp.error(Null, -32700, "Parse error")])
		InvalidRequest(id) => (st, [Mcp.error(id, -32600, "Invalid Request")])
		Response => (st, [])
		Notification(method, params) => {
			if method == "notifications/claude/channel/permission_request" {
				match Mcp.permission_prompt(params) {
					# if the prompt can't be posted the local terminal dialog still works
					Ok(prompt) => {
						_ = Mm.post_message!(st.mm, st.cfg.channel_id, prompt)
						{}
					}
					Err(BadParams) => log!("ignoring malformed permission_request")
				}
			}
			(st, [])
		}
		Request(id, method, params) =>
			match method {
				"initialize" => (st, [Mcp.result(id, Mcp.initialize_result(params))])
				"ping" => (st, [Mcp.result(id, J.obj([]))])
				"tools/list" => (st, [Mcp.result(id, Mcp.tools_list)])
				"tools/call" => {
					(st1, outcome) = call_tool!(st, params)
					match outcome {
						Ok(res) => (st1, [Mcp.result(id, res)])
						Err(msg) => (st1, [Mcp.error(id, -32603, msg)])
					}
				}
				_ => (st, [Mcp.error(id, -32601, "Method not found")])
			}
	}

# ---------------------------------------------------------------------------
# Remote MCP (MATTERMOST_TSNET_LISTEN): loopback backend behind tailscale serve
# ---------------------------------------------------------------------------

## Accept up to 8 queued connections; each is handled to completion (one
## request per connection, `Connection: close`), except event streams,
## which stay open in their session.
poll_remote! = |st, wait_ms|
	match st.remote {
		NoRemote => {
			if wait_ms > 0 {
				_ = Sleep.millis!(wait_ms)
			}
			st
		}
		Listening(r) => {
			var $st = st
			var $wait = wait_ms
			var $more = Bool.True
			var $handled = 0
			while $more and $handled < 8 {
				# After(Duration.zero) times out even with a connection queued; 1 ms is the shortest wait that accepts
				match r.listener.accept!({ accept_timeout: After(Duration.millis(if $wait == 0 1 else $wait)), io_timeout: Duration.seconds(5) }) {
					Ok(conn) => {
						$st = handle_remote!($st, conn.with_line_limit(16_384))
						$wait = 0
						$handled = $handled + 1
					}
					Err(_) => {
						$more = Bool.False
					}
				}
			}
			$st
		}
	}

reply! = |conn, res| {
	_ = conn.write_bytes!(Remote.encode_response(res))
	{}
}

handle_remote! = |st, conn|
	match st.remote {
		NoRemote => st
		Listening(r) =>
			match read_head!(conn) {
				Err(_) => {
					reply!(conn, Remote.text_response(400, "Bad Request"))
					st
				}
				Ok(head) => {
					auth = authenticate!(r, head.headers)
					match Remote.route(head, auth, session_views(r.sessions)) {
						Refuse(res) => {
							reply!(conn, res)
							st
						}
						NewSession =>
							match auth {
								Identified(identity) => remote_post!(st, conn, head, Fresh(identity.id))
								Denied => st
							}
						Post(sid) => remote_post!(st, conn, head, Existing(sid))
						OpenStream(sid) =>
							match conn.write_bytes!(Remote.stream_head.to_utf8()) {
								Ok({}) => {
									stream = conn.with_timeout(Duration.seconds(2))
									{ ..st, remote: Listening({ ..r, sessions: attach_stream(r.sessions, sid, stream) }) }
								}
								Err(_) => st
							}
						CloseSession(sid) => {
							reply!(conn, Remote.text_response(200, ""))
							{ ..st, remote: Listening({ ..r, sessions: r.sessions.keep_if(|s| s.id != sid) }) }
						}
					}
				}
			}
	}

## Serve overwrites X-Forwarded-For with the caller's tailnet address; it
## is looked up through this node's own WhoIs on every request. Any failure
## denies, even for `*`, and the log line carries no details.
authenticate! = |r, headers| {
	identity = match Tsnet.source_address(headers) {
		Ok(ip) =>
			match Tailnet.whois!(r.node.socket, ip) {
				Ok(i) if Tsnet.allowed(i, r.allow) => Ok(i)
				_ => Err(Denied)
			}
		Err(_) => Err(Denied)
	}
	match identity {
		Ok(i) => Identified(i)
		Err(_) => {
			log!("[tsnet] inbound denied: unknown or disallowed tailnet identity")
			Denied
		}
	}
}

remote_post! = |st, conn, head, session| {
	body = match read_body!(conn, head.headers) {
		Ok(text) => text
		Err(TooLarge) => {
			reply!(conn, Remote.text_response(413, "Payload Too Large"))
			return st
		}
		Err(_) => {
			reply!(conn, Remote.text_response(400, "Bad Request"))
			return st
		}
	}
	kind = match session {
		Fresh(_) => Fresh
		Existing(_) => Existing
	}
	match Remote.plan_post(head, body, kind) {
		Reject(res) => {
			reply!(conn, res)
			st
		}
		Initialize(id, params) =>
			match (session, Random.seed_u64!(), Random.seed_u64!()) {
				(Fresh(device_id), Ok(hi), Ok(lo)) =>
					match st.remote {
						Listening(r) => {
							sid = Remote.session_id(hi, lo)
							reply!(conn, { status: 200, headers: [("Content-Type", "application/json"), ("Mcp-Session-Id", sid)], body: Mcp.result(id, Mcp.initialize_result(params)) })
							{ ..st, remote: Listening({ ..r, sessions: r.sessions.append({ id: sid, device_id, stream: NoStream }) }) }
						}
						NoRemote => st
					}
				_ => {
					reply!(conn, Remote.text_response(500, "Internal Server Error"))
					st
				}
			}
		Dispatch(msg) => {
			(st1, out) = respond!(st, msg)
			match out.first() {
				Ok(line) => reply!(conn, Remote.json_response(200, line))
				Err(_) => reply!(conn, { status: 202, headers: [], body: "" })
			}
			st1
		}
	}
}

read_head! = |conn| {
	request_line = conn.read_line!() ? |_| BadRequest
	start = Remote.parse_request_line(request_line)?
	var $headers = []
	var $done = Bool.False
	while !$done {
		line = conn.read_line!() ? |_| BadRequest
		if line.trim_end().is_empty() {
			$done = Bool.True
		} else {
			if $headers.len() >= Remote.max_header_lines {
				return Err(BadRequest)
			}
			$headers = $headers.append(Remote.parse_header_line(line)?)
		}
	}
	Ok({ method: start.method, target: start.target, headers: $headers })
}

## Content-Length or chunked (Serve's proxy forwards HTTP/2 bodies chunked).
read_body! = |conn, headers|
	match Remote.body_framing(headers) {
		NoBody => Ok("")
		Invalid => Err(BadRequest)
		Length(n) =>
			if n > Remote.max_body {
				Err(TooLarge)
			} else if n == 0 {
				Ok("")
			} else {
				conn.read_exactly!(n).map_ok(Str.from_utf8_lossy).map_err(|_| BadRequest)
			}
		Chunked => {
			var $body = []
			var $done = Bool.False
			while !$done {
				size_line = conn.read_line!() ? |_| BadRequest
				size = Remote.parse_chunk_size(size_line) ? |_| BadRequest
				if size == 0 {
					var $trailer = conn.read_line!() ? |_| BadRequest
					while !$trailer.trim_end().is_empty() {
						$trailer = conn.read_line!() ? |_| BadRequest
					}
					$done = Bool.True
				} else {
					if $body.len() + size > Remote.max_body {
						return Err(TooLarge)
					}
					chunk = conn.read_exactly!(size) ? |_| BadRequest
					_ = conn.read_line!() ? |_| BadRequest
					$body = $body.concat(chunk)
				}
			}
			Ok(Str.from_utf8_lossy($body))
		}
	}

ok_text = |text| Ok(Mcp.text_result(text, Bool.False))
err_text = |msg| Ok(Mcp.text_result("error: ${msg}", Bool.True))

call_tool! = |st, params| {
	ch = st.cfg.channel_id
	match Mcp.plan_call(params) {
		Done(res) => (st, Ok(res))
		UnknownTool(name) => (st, Err("unknown tool: ${name}"))
		Reply(channel_id, text) =>
			match Mm.post_message!(st.mm, channel_id, text) {
				Ok({}) => ({ ..st, typing: st.typing.stop(channel_id) }, ok_text("sent"))
				Err(msg) => (st, err_text(msg))
			}
		Post(text) =>
			match Mm.post_message!(st.mm, ch, text) {
				Ok({}) => ({ ..st, typing: st.typing.stop(ch) }, ok_text("sent to ${ch}"))
				Err(msg) => (st, err_text(msg))
			}
		React(post_id, emoji) =>
			match Mm.add_reaction!(st.mm, st.bot_user_id, post_id, emoji) {
				# for silent-archiver agents react is the only voice: it ends typing too
				Ok({}) => ({ ..st, typing: st.typing.stop(ch) }, ok_text("reacted"))
				Err(msg) => (st, err_text(msg))
			}
		History(limit) =>
			match Mm.get_channel_posts!(st.mm, ch, limit) {
				Ok(posts) => {
					names = Mm.resolve_usernames!(st.mm, posts.map(|p| p.user_id))
					(st, ok_text(Inbound.format_channel_posts(posts, names)))
				}
				Err(msg) => (st, err_text(msg))
			}
		Search(query) => {
			team = if st.team_id.is_empty() Mm.get_team_id!(st.mm, ch) else Ok(st.team_id)
			match team {
				Err(msg) => (st, err_text(msg))
				Ok(team_id) => {
					st1 = { ..st, team_id }
					match Mm.search_channel_posts!(st.mm, team_id, ch, query) {
						Ok(posts) => {
							names = Mm.resolve_usernames!(st.mm, posts.map(|p| p.user_id))
							header = if posts.is_empty() "" else "${posts.len().to_str()} match(es) for \"${query}\":\n"
							(st1, ok_text("${header}${Inbound.format_channel_posts(posts, names)}"))
						}
						Err(msg) => (st1, err_text(msg))
					}
				}
			}
		}
	}
}
