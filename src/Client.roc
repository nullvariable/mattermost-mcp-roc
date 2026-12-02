import mcp.JsonValue
import J
import Post

## The Mattermost websocket client's resilience stack (mattermost.ts), as a
## pure state machine: the shell in main.roc feeds it events (time ticks,
## socket opened/lost, frames, backfill results) and executes the commands it
## returns (open/close a socket, send a frame, fetch posts, deliver a post).
##
## Keeping it pure lets `roc test` drive the real logic against a fake
## Mattermost with a virtual clock (ClientTest.roc): Roc's test runner cannot
## run effects, so the reference's in-process HTTP/websocket mock has no
## direct equivalent.
##
## Behaviours, numbered as in docs/PORTING.md:
## 1 ping keepalive · 2 one loss handler per socket · 3 exponential backoff ·
## 4 last-seen persistence (decision only; the file write is in the shell) ·
## 5 backfill on every (re)connect · 6 live-hold · 7 delivered-ids dedupe
Client := {
	token : Str,
	channel_id : Str,
	bot_user_id : Str,
	ping_interval_ms : U64,
	initial_delay_ms : U64,
	max_delay_ms : U64,
	reconnect_delay_ms : U64,
	should_reconnect : Bool,
	seq : U64,
	next_socket_id : U64,
	socket : [Idle, Connecting(U64), Open({ id : U64, next_ping_at : U64 })],
	awaiting_pong : Bool,
	reconnect_at : [Never, At(U64)],
	has_state_file : Bool,
	backfilling : Bool,
	pending_live : List({ post : Post, sender_name : Str }),
	missed : List(Post),
	delivered : List(Str),
}.{
	delivered_max : U64
	delivered_max = 500

	new : { token : Str, channel_id : Str, bot_user_id : Str, ping_interval_ms : U64, reconnect_delay_ms : U64, has_state_file : Bool } -> Client
	new = |cfg| {
		token: cfg.token,
		channel_id: cfg.channel_id,
		bot_user_id: cfg.bot_user_id,
		ping_interval_ms: cfg.ping_interval_ms,
		initial_delay_ms: cfg.reconnect_delay_ms,
		max_delay_ms: 30_000,
		reconnect_delay_ms: cfg.reconnect_delay_ms,
		should_reconnect: Bool.True,
		seq: 1,
		next_socket_id: 1,
		socket: Idle,
		awaiting_pong: Bool.False,
		reconnect_at: Never,
		has_state_file: cfg.has_state_file,
		backfilling: Bool.False,
		pending_live: [],
		missed: [],
		delivered: [],
	}

	## Feed one event; get the new state and the commands to execute, in order.
	step : Client, [
			Start,
			Stop,
			Tick(U64),
			Opened(U64, U64),
			Received(U64, [Text(Str), Activity]),
			Lost(U64, U64),
			BackfillFetched([NoState, Last({ create_at : I64, post_id : Str })], Try(List(Post), Str)),
			NamesResolved(Dict(Str, Str)),
		] -> (Client, List([OpenSocket(U64), CloseSocket(U64), SendWs(U64, Str), FetchBackfill, ResolveNames(List(Str)), Deliver(Post, Str), RecordPosition(Post), Connected, Disconnected, Log(Str)]))
	step = |c, event|
		match event {
			Start => open_socket({ ..c, should_reconnect: Bool.True }, [])
			Stop => {
				cmds = match c.socket {
					Open(s) => [CloseSocket(s.id)]
					Connecting(id) => [CloseSocket(id)]
					Idle => []
				}
				({ ..c, should_reconnect: Bool.False, socket: Idle, awaiting_pong: Bool.False, reconnect_at: Never }, cmds)
			}
			Tick(now) => tick(c, now)
			Opened(id, now) => opened(c, id, now)
			Received(id, msg) => received(c, id, msg)
			Lost(id, now) => on_loss(c, id, now, [])
			BackfillFetched(last, posts) => backfill_fetched(c, last, posts)
			NamesResolved(names) => {
				(c1, cmds) = c.missed.fold(
					({ ..c, missed: [] }, []),
					|(acc, out), p| {
						(next, more) = deliver(acc, p, names.get(p.user_id) ?? "")
						(next, out.concat(more))
					},
				)
				finish_backfill(c1, cmds)
			}
		}

	is_current : Client, U64 -> Bool
	is_current = |c, id|
		match c.socket {
			Open(s) => s.id == id
			Connecting(sid) => sid == id
			Idle => Bool.False
		}

	open_socket = |c, cmds| {
		id = c.next_socket_id
		({ ..c, next_socket_id: id + 1, socket: Connecting(id), reconnect_at: Never }, cmds.append(OpenSocket(id)))
	}

	# -----------------------------------------------------------------------
	# Connect / keepalive / loss
	# -----------------------------------------------------------------------

	opened = |c, id, now|
		match c.socket {
			Connecting(sid) if sid == id => {
				auth = J.encode(J.obj([
					("seq", J.int_value(c.seq.to_i64_wrap())),
					("action", J.string("authentication_challenge")),
					("data", J.obj([("token", J.string(c.token))])),
				]))
				c1 = {
					..c,
					seq: c.seq + 1,
					socket: Open({ id, next_ping_at: now + c.ping_interval_ms }),
					awaiting_pong: Bool.False,
					# reset on successful connect
					reconnect_delay_ms: c.initial_delay_ms,
				}
				start_backfill(c1, [SendWs(id, auth), Connected])
			}
			_ => (c, [])
		}

	## Any frame proves the connection is alive, not just ping replies.
	received = |c, id, msg| {
		match c.socket {
			Open(s) if s.id == id => {
				c1 = { ..c, awaiting_pong: Bool.False }
				match msg {
					Text(text) => handle_event(c1, text)
					Activity => (c1, [])
				}
			}
			_ => (c, [])
		}
	}

	tick = |c, now| {
		(c1, cmds1) =
			match c.socket {
				Open(s) if c.ping_interval_ms > 0 and now >= s.next_ping_at =>
					if c.awaiting_pong {
						# Nothing came back since the last ping: the socket is
						# half-dead (server bounce without a TCP reset).
						on_loss(c, s.id, now, [Log("ping unanswered; forcing reconnect"), CloseSocket(s.id)])
					} else {
						ping = J.encode(J.obj([("seq", J.int_value(c.seq.to_i64_wrap())), ("action", J.string("ping"))]))
						(
							{ ..c, seq: c.seq + 1, awaiting_pong: Bool.True, socket: Open({ ..s, next_ping_at: now + c.ping_interval_ms }) },
							[SendWs(s.id, ping)],
						)
					}
				_ => (c, [])
			}
		match c1.reconnect_at {
			At(t) if now >= t and c1.socket == Idle and c1.should_reconnect => open_socket(c1, cmds1)
			_ => (c1, cmds1)
		}
	}

	## The single loss handler. A real close and a keepalive teardown both
	## land here; only the first for a given socket id does anything, so a
	## reconnect is scheduled at most once per socket.
	on_loss = |c, id, now, cmds|
		if !is_current(c, id) {
			(c, cmds)
		} else {
			c1 = { ..c, socket: Idle, awaiting_pong: Bool.False }
			if c1.should_reconnect {
				delay = c1.reconnect_delay_ms
				(
					{ ..c1, reconnect_at: At(now + delay), reconnect_delay_ms: min_u64(delay * 2, c1.max_delay_ms) },
					cmds.append(Disconnected),
				)
			} else {
				(c1, cmds.append(Disconnected))
			}
		}

	min_u64 : U64, U64 -> U64
	min_u64 = |a, b| if a < b a else b

	# -----------------------------------------------------------------------
	# Delivery, backfill, live-hold
	# -----------------------------------------------------------------------

	handle_event = |c, text|
		match J.parse(text) {
			Err(_) => (c, [])
			Ok(frame) =>
				if J.str(frame, "event") != "posted" {
					(c, [])
				} else if J.str(frame.get_or_null("broadcast"), "channel_id") != c.channel_id {
					(c, [])
				} else {
					data = frame.get_or_null("data")
					match Post.parse(J.str(data, "post")) {
						Err(_) => (c, [])
						Ok(post) => {
							ev = { post, sender_name: J.str(data, "sender_name") }
							if c.backfilling {
								({ ..c, pending_live: c.pending_live.append(ev) }, [])
							} else {
								deliver(c, ev.post, ev.sender_name)
							}
						}
					}
				}
		}

	## Single funnel for live and backfilled posts: echo filter, dedupe,
	## then the shell persists the position and runs the inbound pipeline.
	deliver = |c, post, sender_name|
		if post.user_id == c.bot_user_id or c.delivered.contains(post.id) {
			(c, [])
		} else {
			ids = c.delivered.append(post.id)
			trimmed = if ids.len() > delivered_max ids.drop_first(ids.len() - delivered_max) else ids
			({ ..c, delivered: trimmed }, [Deliver(post, sender_name)])
		}

	start_backfill = |c, cmds|
		if !c.has_state_file or c.backfilling {
			(c, cmds)
		} else {
			({ ..c, backfilling: Bool.True }, cmds.append(FetchBackfill))
		}

	backfill_fetched = |c, last, fetched|
		match fetched {
			Err(msg) => finish_backfill(c, [Log("backfill failed: ${msg}")])
			Ok(posts) =>
				match last {
					# First-ever run: record the newest position, replay nothing.
					NoState =>
						match posts.first() {
							Ok(newest) => finish_backfill(c, [RecordPosition(newest)])
							Err(_) => finish_backfill(c, [])
						}
					Last(pos) => {
						missed = posts
							.keep_if(|p| p.create_at > pos.create_at and p.id != pos.post_id)
							.keep_if(|p| p.user_id != c.bot_user_id)
							.sort_with(|a, b| a.create_at.order_relative_to(b.create_at))
						if missed.is_empty() {
							finish_backfill(c, [])
						} else {
							(
								{ ..c, missed },
								[
									Log("backfilling ${missed.len().to_str()} post(s) missed while disconnected"),
									ResolveNames(missed.map(|p| p.user_id)),
								],
							)
						}
					}
				}
		}

	## Live posts that arrived mid-backfill were held back to preserve
	## ordering; flush them now (deliver dedupes any overlap).
	finish_backfill = |c, cmds| {
		held = c.pending_live
		held.fold(
			({ ..c, backfilling: Bool.False, pending_live: [] }, cmds),
			|(acc, out), ev| {
				(next, more) = deliver(acc, ev.post, ev.sender_name)
				(next, out.concat(more))
			},
		)
	}

	# -----------------------------------------------------------------------
	# Last-seen file (behaviour 4)
	# -----------------------------------------------------------------------

	## `{create_at, post_id}`; anything else (missing, corrupt, wrong types)
	## counts as no recorded position.
	parse_last_seen : Str -> [NoState, Last({ create_at : I64, post_id : Str })]
	parse_last_seen = |text|
		match J.parse(text) {
			Ok(v) =>
				match (v.get("create_at"), v.get("post_id")) {
					(Ok(Number(_)), Ok(String(post_id))) =>
						match J.int(v, "create_at") {
							Ok(create_at) => Last({ create_at, post_id })
							Err(_) => NoState
						}
					_ => NoState
				}
			Err(_) => NoState
		}

	## The new file content, or Unchanged if it would move the position
	## backwards (or sideways).
	advance_last_seen : [NoState, Last({ create_at : I64, post_id : Str })], Post -> [Unchanged, Write(Str)]
	advance_last_seen = |current, post|
		match current {
			Last(cur) if cur.create_at >= post.create_at => Unchanged
			_ => Write(J.encode(J.obj([("create_at", J.int_value(post.create_at)), ("post_id", J.string(post.id))])))
		}
}

expect Client.parse_last_seen("{\"create_at\":100,\"post_id\":\"p0\"}") == Last({ create_at: 100, post_id: "p0" })
expect Client.parse_last_seen("{\"create_at\":\"100\",\"post_id\":\"p0\"}") == NoState
expect Client.parse_last_seen("garbage") == NoState
expect Client.advance_last_seen(NoState, Post.mk("p1", 200, "u")) == Write("{\"create_at\":200,\"post_id\":\"p1\"}")
expect Client.advance_last_seen(Last({ create_at: 300, post_id: "p2" }), Post.mk("p1", 200, "u")) == Unchanged
expect Client.advance_last_seen(Last({ create_at: 200, post_id: "p1" }), Post.mk("p1b", 200, "u")) == Unchanged
