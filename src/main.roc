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
	})
}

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
	mm = { url: cfg.url, token: cfg.token }
	access = match Path.read_utf8!(Path.utf8("${cfg.state_dir}/access.json")) {
		Ok(text) => Access.parse(text)
		Err(_) => Access.open
	}
	_ = Path.create_all!(Path.utf8(cfg.dedup_dir))
	stdin = Cmd.new("cat").stdin(Inherit).stdout(Pipe).spawn!() ? |e| "cannot read stdin through cat: ${Str.inspect(e)}"
	bot_user_id = Mm.get_bot_user_id!(mm)?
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
	}
	var $st = dispatch!(st0, Start)
	var $running = Bool.True
	while $running {
		# 1. MCP requests from the client
		wait = match $st.ws {
			NoSocket => poll_ms * 2
			Socket(_) => poll_ms
		}
		match stdin.read!(Duration.millis(wait)) {
			Ok(Stdout(bytes)) => {
				$st = read_lines!($st, bytes)
			}
			Ok(Stderr(_)) => {}
			Err(CmdErr(IOErr(TimedOut))) => {}
			Err(EndOfInput) => {
				log!("stdin closed; exiting")
				$running = Bool.False
			}
			Err(other) => {
				log!("stdin read failed: ${Str.inspect(other)}; exiting")
				$running = Bool.False
			}
		}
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
	}
	Ok({})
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
		Ok(verdict) => emit!(Mcp.permission_notification(verdict))
		Err(NoMatch) =>
			emit!(Mcp.channel_notification({
				content: Inbound.apply_inbound_prefix(post.message, st.cfg.inbound_prefix),
				channel_id: post.channel_id,
				post_id: post.id,
				user_id: post.user_id,
				username: sender_name,
				ts: Inbound.iso8601(post.create_at),
			}))
	}
	st1
}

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

handle_line! = |st, line|
	match Mcp.parse_line(line) {
		ParseError => {
			emit!(Mcp.error(Null, -32700, "Parse error"))
			st
		}
		InvalidRequest(id) => {
			emit!(Mcp.error(id, -32600, "Invalid Request"))
			st
		}
		Response => st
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
			st
		}
		Request(id, method, params) =>
			match method {
				"initialize" => {
					emit!(Mcp.result(id, Mcp.initialize_result(params)))
					st
				}
				"ping" => {
					emit!(Mcp.result(id, J.obj([])))
					st
				}
				"tools/list" => {
					emit!(Mcp.result(id, Mcp.tools_list))
					st
				}
				"tools/call" => {
					(st1, outcome) = call_tool!(st, params)
					match outcome {
						Ok(res) => emit!(Mcp.result(id, res))
						Err(msg) => emit!(Mcp.error(id, -32603, msg))
					}
					st1
				}
				_ => {
					emit!(Mcp.error(id, -32601, "Method not found"))
					st
				}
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
