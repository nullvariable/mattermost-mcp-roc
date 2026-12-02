## Typing keepalive schedule (server.ts startTyping/stopTyping). Mattermost
## fades the indicator after ~5s, so it is re-sent every 4s while the agent
## works, cleared by reply/post/react, with a 5-minute hard stop.
##
## Pure: `start`/`tick` return the channels to POST a typing event for.
Typing := { active : Dict(Str, { next_at : U64, deadline : U64 }) }.{
	interval_ms : U64
	interval_ms = 4_000

	max_ms : U64
	max_ms = 300_000

	empty : Typing
	empty = { active: Dict.empty() }

	## Restart the keepalive for a channel; send one indicator immediately.
	start : Typing, Str, U64 -> (Typing, List(Str))
	start = |t, channel_id, now| (
		{ active: t.active.insert(channel_id, { next_at: now + interval_ms, deadline: now + max_ms }) },
		[channel_id],
	)

	stop : Typing, Str -> Typing
	stop = |t, channel_id| { active: t.active.remove(channel_id) }

	is_active : Typing, Str -> Bool
	is_active = |t, channel_id| t.active.contains(channel_id)

	tick : Typing, U64 -> (Typing, List(Str))
	tick = |t, now|
		t.active.fold(
			({ active: t.active }, []),
			|(acc, due), channel_id, timer|
				if now < timer.next_at {
					(acc, due)
				} else if now > timer.deadline {
					(stop(acc, channel_id), due)
				} else {
					({ active: acc.active.insert(channel_id, { ..timer, next_at: timer.next_at + interval_ms }) }, due.append(channel_id))
				},
		)
}

expect {
	(t, first) = Typing.start(Typing.empty, "c1", 0)
	(_, at_3s) = Typing.tick(t, 3_000)
	(t2, at_4s) = Typing.tick(t, 4_000)
	(_, at_8s) = Typing.tick(t2, 8_000)
	first == ["c1"] and at_3s == [] and at_4s == ["c1"] and at_8s == ["c1"]
}

expect {
	# a reply/post/react clears it
	(t, _) = Typing.start(Typing.empty, "c1", 0)
	(_, due) = Typing.tick(Typing.stop(t, "c1"), 4_000)
	due == []
}

expect {
	# hard stop after 5 minutes, even with no reply
	(t0, _) = Typing.start(Typing.empty, "c1", 0)
	t = List.repeat(0, 75).fold_with_index(t0, |acc, _, i| Typing.tick(acc, (i + 1) * 4_000).0)
	(after, due) = Typing.tick(t, 304_000)
	due == [] and !Typing.is_active(after, "c1")
}

expect {
	# restarting resets the deadline
	(t0, _) = Typing.start(Typing.empty, "c1", 0)
	(t1, _) = Typing.start(t0, "c1", 299_000)
	(_, due) = Typing.tick(t1, 303_000)
	due == ["c1"]
}
