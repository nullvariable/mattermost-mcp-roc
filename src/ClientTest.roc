import J
import Post
import Client

## Fake Mattermost + virtual clock for the Client state machine — the
## counterpart of `makeMockMM` in mattermost.test.ts. It plays both the
## server (posts, ping replies, connection counting) and the effectful shell
## (executing the client's commands, persisting the last-seen "file"), and
## advances time in 10ms steps so timer behaviour is deterministic.
##
## `fetch_latency_ms` delays the backfill fetch result, which opens the same
## race window the reference test gets from a real HTTP round trip.
ClientTest :: [].{
	bot_id : Str
	bot_id = "bot-user"

	sim = |opts| {
		now: 0,
		client: Client.new({
			token: "t",
			channel_id: "chan1",
			bot_user_id: bot_id,
			ping_interval_ms: opts.ping_interval_ms,
			reconnect_delay_ms: opts.reconnect_delay_ms,
			has_state_file: opts.has_state_file,
		}),
		posts: opts.posts,
		respond_to_pings: opts.respond_to_pings,
		fetch_latency_ms: opts.fetch_latency_ms,
		state_file: opts.state_file,
		ws_connections: 0,
		opened_at: [],
		pings: 0,
		closed: [],
		disconnects: 0,
		delivered: [],
		inbox: [],
	}

	defaults = {
		ping_interval_ms: 0,
		reconnect_delay_ms: 20,
		has_state_file: Bool.False,
		posts: [],
		respond_to_pings: Bool.True,
		fetch_latency_ms: 0,
		state_file: Absent,
	}

	## client.connect()
	connect = |s| drain(apply(s, Start))

	## client.disconnect()
	disconnect = |s| drain(apply(s, Stop))

	## Run the virtual clock forward.
	advance = |s, ms| {
		end = s.now + ms
		var $s = drain(s)
		while $s.now < end {
			$s = drain(apply({ ..$s, now: $s.now + 10 }, Tick($s.now + 10)))
		}
		$s
	}

	## Process every inbox event that is due, including ones they enqueue.
	drain = |s| {
		var $s = s
		var $go = Bool.True
		while $go {
			match $s.inbox.find_first_index(|item| item.at <= $s.now) {
				Ok(i) => {
					item = $s.inbox.get(i) ?? { at: 0, event: Tick(0) }
					$s = apply({ ..$s, inbox: $s.inbox.drop_at(i) }, item.event)
				}
				Err(_) => {
					$go = Bool.False
				}
			}
		}
		$s
	}

	schedule = |s, delay, event| { ..s, inbox: s.inbox.append({ at: s.now + delay, event }) }

	apply = |s, event| {
		(client, cmds) = Client.step(s.client, event)
		cmds.fold({ ..s, client }, |acc, cmd| exec(acc, cmd))
	}

	exec = |s, cmd|
		match cmd {
			OpenSocket(id) => schedule({ ..s, ws_connections: s.ws_connections + 1, opened_at: s.opened_at.append(s.now) }, 0, Opened(id, s.now))
			CloseSocket(id) => { ..s, closed: s.closed.append(id) }
			SendWs(id, text) => {
				frame = J.parse(text) ?? Null
				if J.str(frame, "action") == "ping" {
					s1 = { ..s, pings: s.pings + 1 }
					if s.respond_to_pings {
						reply = J.encode(J.obj([("status", J.string("OK")), ("seq_reply", frame.get_or_null("seq"))]))
						schedule(s1, 0, Received(id, Text(reply)))
					} else {
						s1
					}
				} else {
					s
				}
			}
			FetchBackfill => {
				last = match s.state_file {
					Present(text) => Client.parse_last_seen(text)
					Absent => NoState
				}
				newest_first = s.posts.sort_with(|a, b| b.create_at.order_relative_to(a.create_at))
				schedule(s, s.fetch_latency_ms, BackfillFetched(last, Ok(newest_first)))
			}
			ResolveNames(_) => schedule(s, 0, NamesResolved(Dict.from_list([("user-id", "alice")])))
			Deliver(post, sender_name) => {
				s1 = save(s, post)
				{ ..s1, delivered: s1.delivered.append({ id: post.id, sender_name }) }
			}
			RecordPosition(post) => save(s, post)
			Disconnected => { ..s, disconnects: s.disconnects + 1 }
			Connected => s
			Log(_) => s
		}

	save = |s, post| {
		current = match s.state_file {
			Present(text) => Client.parse_last_seen(text)
			Absent => NoState
		}
		match Client.advance_last_seen(current, post) {
			Write(text) => { ..s, state_file: Present(text) }
			Unchanged => s
		}
	}

	## mm.sendPosted(post): a `posted` frame on the current socket.
	send_posted = |s, post| {
		frame = J.encode(J.obj([
			("event", J.string("posted")),
			("broadcast", J.obj([("channel_id", J.string(post.channel_id))])),
			("data", J.obj([("post", J.string(J.encode(Post.to_json(post)))), ("sender_name", J.string("alice"))])),
		]))
		match s.client.socket {
			Open(sock) => drain(schedule(s, 0, Received(sock.id, Text(frame))))
			_ => s
		}
	}

	ids = |s| s.delivered.map(|d| d.id)

	state_post_id = |s|
		match s.state_file {
			Present(text) =>
				match Client.parse_last_seen(text) {
					Last(pos) => pos.post_id
					NoState => "(corrupt)"
				}
			Absent => "(absent)"
		}

	has_state = |s| ["p0", "p1", "p2"].len() > 0 and s.state_file != Absent

	seen = |create_at, post_id| Present(J.encode(J.obj([("create_at", J.int_value(create_at)), ("post_id", J.string(post_id))])))
}

# ===========================================================================
# The seven client behaviours of mattermost.test.ts
# ===========================================================================

# 'sends ping actions on the configured interval'
expect {
	s = ClientTest.sim({ ..ClientTest.defaults, ping_interval_ms: 40, reconnect_delay_ms: 20 })
		|> ClientTest.connect
		|> ClientTest.advance(180)
		|> ClientTest.disconnect
	s.pings >= 2 and s.ws_connections == 1
}

# 'reconnects when pings go unanswered on a half-dead connection'
expect {
	s = ClientTest.sim({ ..ClientTest.defaults, ping_interval_ms: 40, reconnect_delay_ms: 20, respond_to_pings: Bool.False })
		|> ClientTest.connect
		|> ClientTest.advance(400)
		|> ClientTest.disconnect
	# tick1 sends a ping, tick2 sees no reply and forces a reconnect
	s.ws_connections >= 2 and s.closed.len() >= 1
}

# 'backfills posts missed while disconnected, oldest first'
expect {
	s = ClientTest.sim({
		..ClientTest.defaults,
		has_state_file: Bool.True,
		posts: [Post.mk("p0", 100, "user-id"), Post.mk("p1", 200, "user-id"), Post.mk("p2", 300, "user-id")],
		state_file: ClientTest.seen(100, "p0"),
	})
		|> ClientTest.connect
		|> ClientTest.advance(200)
		|> ClientTest.disconnect
	ClientTest.ids(s) == ["p1", "p2"]
	# sender resolved for backfilled posts
	and (s.delivered.first().map_ok(|d| d.sender_name) ?? "") == "alice"
	# state file advanced to the newest delivered post
	and ClientTest.state_post_id(s) == "p2"
}

# 'first connect with no state file records position without replaying history'
expect {
	s = ClientTest.sim({ ..ClientTest.defaults, has_state_file: Bool.True, posts: [Post.mk("p0", 100, "user-id"), Post.mk("p1", 200, "user-id")] })
		|> ClientTest.connect
		|> ClientTest.advance(200)
		|> ClientTest.disconnect
	s.delivered == [] and ClientTest.has_state(s) and ClientTest.state_post_id(s) == "p1"
}

# 'backfill skips the bot's own posts'
expect {
	s = ClientTest.sim({
		..ClientTest.defaults,
		has_state_file: Bool.True,
		posts: [Post.mk("p0", 100, "user-id"), Post.mk("own", 200, ClientTest.bot_id), Post.mk("p1", 300, "user-id")],
		state_file: ClientTest.seen(100, "p0"),
	})
		|> ClientTest.connect
		|> ClientTest.advance(200)
		|> ClientTest.disconnect
	ClientTest.ids(s) == ["p1"]
}

# 'a post arriving both live and via backfill is delivered once'
expect {
	p1 = Post.mk("p1", 200, "user-id")
	s0 = ClientTest.sim({
		..ClientTest.defaults,
		has_state_file: Bool.True,
		posts: [Post.mk("p0", 100, "user-id"), p1],
		state_file: ClientTest.seen(100, "p0"),
		fetch_latency_ms: 30,
	})
		|> ClientTest.connect
	# live event races the in-flight backfill fetch: it is held, not delivered
	s1 = ClientTest.send_posted(s0, p1)
	held = s1.client.pending_live.len() == 1 and s1.delivered == []
	s = s1 |> ClientTest.advance(250) |> ClientTest.disconnect
	held and ClientTest.ids(s) == ["p1"]
}

# 'live posts advance the persisted last-seen position'
expect {
	s = ClientTest.sim({ ..ClientTest.defaults, has_state_file: Bool.True, state_file: ClientTest.seen(100, "p0") })
		|> ClientTest.connect
		|> ClientTest.advance(50)
		|> ClientTest.send_posted(Post.mk("p9", 900, "user-id"))
		|> ClientTest.advance(150)
		|> ClientTest.disconnect
	ClientTest.ids(s) == ["p9"] and ClientTest.state_post_id(s) == "p9"
}

# ===========================================================================
# Remaining resilience behaviours from the brief
# ===========================================================================

# 1. any inbound frame (not just a pong) clears the awaiting flag
expect {
	s0 = ClientTest.sim({ ..ClientTest.defaults, ping_interval_ms: 40, respond_to_pings: Bool.False })
		|> ClientTest.connect
	# keep the socket chatty with non-pong traffic between ping ticks
	s = [1, 2, 3, 4, 5, 6, 7, 8].fold(s0, |acc, _| {
		a1 = ClientTest.advance(acc, 30)
		sock = match a1.client.socket {
			Open(o) => o.id
			_ => 0
		}
		ClientTest.drain(ClientTest.schedule(a1, 0, Received(sock, Text("{\"event\":\"typing\"}"))))
	})
	s.pings >= 4 and s.ws_connections == 1
}

# 1. interval 0 disables keepalive
expect {
	s = ClientTest.sim({ ..ClientTest.defaults, ping_interval_ms: 0, respond_to_pings: Bool.False })
		|> ClientTest.connect
		|> ClientTest.advance(500)
	s.pings == 0 and s.ws_connections == 1
}

# 2. a keepalive teardown followed by a late close event for the same socket
#    runs the loss handler once and schedules one reconnect
expect {
	s0 = ClientTest.sim({ ..ClientTest.defaults, ping_interval_ms: 40, reconnect_delay_ms: 1000, respond_to_pings: Bool.False })
		|> ClientTest.connect
		|> ClientTest.advance(80)
	torn_down = s0.closed == [1] and s0.disconnects == 1
	s1 = ClientTest.drain(ClientTest.schedule(s0, 0, Lost(1, s0.now)))
	torn_down
	and s1.disconnects == 1
	and s1.client.reconnect_delay_ms == 2000
	and s1.client.reconnect_at == At(80 + 1000)
}

# 2. a close event for a stale socket after reconnecting is ignored
expect {
	s0 = ClientTest.sim({ ..ClientTest.defaults, reconnect_delay_ms: 20 })
		|> ClientTest.connect
	s1 = ClientTest.drain(ClientTest.schedule(s0, 0, Lost(1, 0))) |> ClientTest.advance(30)
	s2 = ClientTest.drain(ClientTest.schedule(s1, 0, Lost(1, s1.now)))
	s1.ws_connections == 2 and s2.disconnects == 1 and Client.is_current(s2.client, 2)
}

# 3. backoff: 1s, doubling per failure, capped at 30s, reset on success
expect {
	c0 = Client.new({ token: "t", channel_id: "chan1", bot_user_id: "b", ping_interval_ms: 0, reconnect_delay_ms: 1000, has_state_file: Bool.False })
	(c1, _) = Client.step(c0, Start)
	# fail every connect attempt; record the scheduled delays
	fails = [1, 2, 3, 4, 5, 6, 7].fold(
		{ c: c1, now: 0, delays: [] },
		|acc, _| {
			sock = match acc.c.socket {
				Connecting(id) => id
				_ => 0
			}
			(lost, _) = Client.step(acc.c, Lost(sock, acc.now))
			at = match lost.reconnect_at {
				At(t) => t
				Never => 0
			}
			(reopened, _) = Client.step(lost, Tick(at))
			{ c: reopened, now: at, delays: acc.delays.append(at - acc.now) }
		},
	)
	sock2 = match fails.c.socket {
		Connecting(id) => id
		_ => 0
	}
	(ok, _) = Client.step(fails.c, Opened(sock2, fails.now))
	fails.delays == [1000, 2000, 4000, 8000, 16000, 30000, 30000] and ok.reconnect_delay_ms == 1000
}

# 3. no reconnect after disconnect()
expect {
	s0 = ClientTest.sim({ ..ClientTest.defaults, reconnect_delay_ms: 20 }) |> ClientTest.connect |> ClientTest.disconnect
	s = ClientTest.drain(ClientTest.schedule(s0, 0, Lost(1, 0))) |> ClientTest.advance(200)
	s.ws_connections == 1
}

# 4. the position never moves backwards (an older live post after a newer one)
expect {
	s = ClientTest.sim({ ..ClientTest.defaults, has_state_file: Bool.True, state_file: ClientTest.seen(100, "p0") })
		|> ClientTest.connect
		|> ClientTest.advance(20)
		|> ClientTest.send_posted(Post.mk("p9", 900, "user-id"))
		|> ClientTest.send_posted(Post.mk("p5", 500, "user-id"))
	ClientTest.ids(s) == ["p9", "p5"] and ClientTest.state_post_id(s) == "p9"
}

# 5. backfill runs again on every reconnect, picking up posts made while down
expect {
	s0 = ClientTest.sim({ ..ClientTest.defaults, has_state_file: Bool.True, state_file: ClientTest.seen(100, "p0"), posts: [Post.mk("p0", 100, "user-id")], reconnect_delay_ms: 20 })
		|> ClientTest.connect
		|> ClientTest.advance(10)
	nothing_yet = s0.delivered == []
	# the socket drops; a post is made while we're disconnected
	s1 = ClientTest.drain(ClientTest.schedule(s0, 0, Lost(1, s0.now)))
	s2 = { ..s1, posts: s1.posts.append(Post.mk("p1", 200, "user-id")) } |> ClientTest.advance(100)
	nothing_yet and s2.ws_connections == 2 and ClientTest.ids(s2) == ["p1"]
}

# 6. live-hold preserves order: held live posts flush after the backfilled ones
expect {
	s = ClientTest.sim({
		..ClientTest.defaults,
		has_state_file: Bool.True,
		posts: [Post.mk("p0", 100, "user-id"), Post.mk("p1", 200, "user-id")],
		state_file: ClientTest.seen(100, "p0"),
		fetch_latency_ms: 30,
	})
		|> ClientTest.connect
		|> ClientTest.send_posted(Post.mk("p2", 300, "user-id"))
		|> ClientTest.advance(100)
	ClientTest.ids(s) == ["p1", "p2"]
}

# 7. echoes of the bot's own posts are never delivered; repeats are deduped
expect {
	s = ClientTest.sim(ClientTest.defaults)
		|> ClientTest.connect
		|> ClientTest.send_posted(Post.mk("own", 100, ClientTest.bot_id))
		|> ClientTest.send_posted(Post.mk("a", 200, "user-id"))
		|> ClientTest.send_posted(Post.mk("a", 200, "user-id"))
	ClientTest.ids(s) == ["a"]
}

# 7. the delivered-ids set is capped at 500, evicting the oldest
expect {
	c0 = Client.new({ token: "t", channel_id: "chan1", bot_user_id: "b", ping_interval_ms: 0, reconnect_delay_ms: 20, has_state_file: Bool.False })
	(c1, _) = Client.step(c0, Start)
	(c2, _) = Client.step(c1, Opened(1, 0))
	frame = |id| "{\"event\":\"posted\",\"broadcast\":{\"channel_id\":\"chan1\"},\"data\":{\"post\":\"{\\\"id\\\":\\\"${id}\\\",\\\"user_id\\\":\\\"u\\\",\\\"create_at\\\":1}\"}}"
	(c3, n) = List.repeat(0, 501).fold_with_index(
		(c2, 0),
		|(acc, count), _, i| {
			(next, cmds) = Client.step(acc, Received(1, Text(frame("id${i.to_str()}"))))
			(next, count + cmds.len())
		},
	)
	# id0 was evicted, so it is deliverable again; id500 is still remembered
	(_, again) = Client.step(c3, Received(1, Text(frame("id0"))))
	(_, recent) = Client.step(c3, Received(1, Text(frame("id500"))))
	n == 501 and c3.delivered.len() == 500 and again.len() == 1 and recent.len() == 0
}

# frames for other channels, non-posted events, and garbage are ignored
expect {
	s0 = ClientTest.sim(ClientTest.defaults) |> ClientTest.connect
	s1 = ClientTest.send_posted(s0, { ..Post.mk("x", 1, "user-id"), channel_id: "other" })
	s2 = ClientTest.drain(ClientTest.schedule(s1, 0, Received(1, Text("not json"))))
	s3 = ClientTest.drain(ClientTest.schedule(s2, 0, Received(1, Text("{\"event\":\"posted\",\"broadcast\":{\"channel_id\":\"chan1\"},\"data\":{\"post\":\"{bad\"}}"))))
	s3.delivered == []
}

# a failed backfill still flushes held live posts
expect {
	c0 = Client.new({ token: "t", channel_id: "chan1", bot_user_id: "b", ping_interval_ms: 0, reconnect_delay_ms: 20, has_state_file: Bool.True })
	(c1, _) = Client.step(c0, Start)
	(c2, cmds2) = Client.step(c1, Opened(1, 0))
	frame = "{\"event\":\"posted\",\"broadcast\":{\"channel_id\":\"chan1\"},\"data\":{\"post\":\"{\\\"id\\\":\\\"live\\\",\\\"user_id\\\":\\\"u\\\",\\\"create_at\\\":5}\"}}"
	(c3, held) = Client.step(c2, Received(1, Text(frame)))
	(_, flushed) = Client.step(c3, BackfillFetched(Last({ create_at: 1, post_id: "p0" }), Err("Failed to fetch posts: 500")))
	cmds2.contains(FetchBackfill) and held == [] and flushed.len() == 2
}
