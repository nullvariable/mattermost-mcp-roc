import Post

## Pure inbound-pipeline helpers: ports of inbound.ts (minus the tmux-inject
## and attachment helpers, which are out of scope) plus the small parsers
## server.ts did with regexes (permission verdict, .env lines, emoji colons).
Inbound :: [].{
	# ---------------------------------------------------------------------
	# System-event filter (MATTERMOST_ALLOW_SYSTEM_EVENTS)
	# ---------------------------------------------------------------------

	## Unset/blank -> drop every system_* post; "all" -> forward all; a
	## comma list -> forward only those types (case-insensitive).
	parse_system_allowlist : Str -> [All, Types(List(Str))]
	parse_system_allowlist = |spec| {
		s = spec.trim().with_ascii_lowercased()
		if s == "all" {
			All
		} else {
			Types(s.split_on(",").map(Str.trim).keep_if(|t| !t.is_empty()))
		}
	}

	is_suppressed_system_post : Str, [All, Types(List(Str))] -> Bool
	is_suppressed_system_post = |post_type, allow| {
		t = post_type.trim().with_ascii_lowercased()
		if !t.starts_with("system_") {
			Bool.False
		} else {
			match allow {
				All => Bool.False
				Types(types) => !types.contains(t)
			}
		}
	}

	# ---------------------------------------------------------------------
	# MATTERMOST_INBOUND_PREFIX
	# ---------------------------------------------------------------------

	## Empty/whitespace prefix returns the message byte-for-byte; otherwise
	## the trimmed prefix leads the body with a blank-line separator.
	apply_inbound_prefix : Str, Str -> Str
	apply_inbound_prefix = |message, prefix| {
		p = prefix.trim()
		if p.is_empty() message else "${p}\n\n${message}"
	}

	# ---------------------------------------------------------------------
	# history / search rendering
	# ---------------------------------------------------------------------

	## Newest-first posts (API order) -> oldest-first transcript lines of
	## `[YYYY-MM-DD HH:MM] username: text`.
	format_channel_posts : List(Post), Dict(Str, Str) -> Str
	format_channel_posts = |posts, usernames|
		if posts.is_empty() {
			"(no messages found)"
		} else {
			lines = posts.fold_rev(
				[],
				|p, acc| {
					known = usernames.get(p.user_id) ?? ""
					who = if known.is_empty() "user:${first_bytes(p.user_id, 8)}" else known
					when = first_bytes(iso8601(p.create_at), 16).replace_each("T", " ")
					collapsed = collapse_newlines(p.message)
					text = if collapsed.is_empty() "(no text / attachment)" else collapsed
					acc.append("[${when}] ${who}: ${text}")
				},
			)
			Str.join_with(lines, "\n")
		}

	## `.replace(/\s*\n\s*/g, ' ').trim()`: every run of whitespace that
	## contains a newline becomes one space.
	collapse_newlines : Str -> Str
	collapse_newlines = |text| {
		parts = text.split_on("\n")
		count = parts.len()
		if count <= 1 {
			text.trim()
		} else {
			kept = parts.map_with_index(|part, i|
				if i == 0 {
					part.trim_end()
				} else if i + 1 == count {
					part.trim_start()
				} else {
					part.trim()
				})
			# Interior pieces that were pure whitespace merge into the
			# surrounding run, as the greedy \s* in the regex does.
			merged = kept.fold_with_index(
				[],
				|acc, piece, i| if i == 0 or i + 1 == count or !piece.is_empty() acc.append(piece) else acc,
			)
			Str.join_with(merged, " ").trim()
		}
	}

	first_bytes : Str, U64 -> Str
	first_bytes = |text, count| Str.from_utf8_lossy(text.to_utf8().take_first(count))

	# ---------------------------------------------------------------------
	# Time: ms epoch -> ISO 8601, as JS Date#toISOString
	# ---------------------------------------------------------------------

	iso8601 : I64 -> Str
	iso8601 = |ms| {
		day_ms = 86_400_000
		days = floor_div(ms, day_ms)
		rem = ms - days * day_ms
		{ year, month, day } = civil_from_days(days)
		hh = rem // 3_600_000
		mm = (rem // 60_000) % 60
		ss = (rem // 1000) % 60
		milli = rem % 1000
		"${pad(year, 4)}-${pad(month, 2)}-${pad(day, 2)}T${pad(hh, 2)}:${pad(mm, 2)}:${pad(ss, 2)}.${pad(milli, 3)}Z"
	}

	floor_div : I64, I64 -> I64
	floor_div = |a, b| {
		q = a // b
		if a % b != 0 and a < 0 q - 1 else q
	}

	## Howard Hinnant's days-from-civil inverse.
	civil_from_days : I64 -> { year : I64, month : I64, day : I64 }
	civil_from_days = |days| {
		z = days + 719_468
		era = floor_div(z, 146_097)
		doe = z - era * 146_097
		yoe = (doe - doe // 1460 + doe // 36_524 - doe // 146_096) // 365
		doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
		mp = (5 * doy + 2) // 153
		day = doy - (153 * mp + 2) // 5 + 1
		month = if mp < 10 mp + 3 else mp - 9
		year = yoe + era * 400 + (if month <= 2 1 else 0)
		{ year, month, day }
	}

	pad : I64, U64 -> Str
	pad = |num, width| {
		digits = num.to_str()
		missing = width - Inbound.min_u64(width, digits.to_utf8().len())
		"${Str.repeat("0", missing)}${digits}"
	}

	min_u64 : U64, U64 -> U64
	min_u64 = |a, b| if a < b a else b

	# ---------------------------------------------------------------------
	# Permission verdict: /^\s*(y|yes|n|no)\s+([a-km-z]{5})\s*$/i
	# ---------------------------------------------------------------------

	parse_permission_verdict : Str -> Try({ request_id : Str, behavior : Str }, [NoMatch])
	parse_permission_verdict = |message| {
		tokens = message.to_utf8().split_on(' ').join_map(|chunk| split_ws(chunk)).keep_if(|t| !t.is_empty())
		match tokens {
			[word_bytes, id_bytes] => {
				word = Str.from_utf8_lossy(word_bytes).with_ascii_lowercased()
				id = Str.from_utf8_lossy(id_bytes).with_ascii_lowercased()
				id_ok = id_bytes.len() == 5 and id.to_utf8().all(|c| c >= 'a' and c <= 'z' and c != 'l')
				if !id_ok {
					Err(NoMatch)
				} else if word == "y" or word == "yes" {
					Ok({ request_id: id, behavior: "allow" })
				} else if word == "n" or word == "no" {
					Ok({ request_id: id, behavior: "deny" })
				} else {
					Err(NoMatch)
				}
			}
			_ => Err(NoMatch)
		}
	}

	## Split on the remaining ASCII whitespace bytes (\t \n \v \f \r).
	split_ws : List(U8) -> List(List(U8))
	split_ws = |bytes|
		bytes.fold(
			[[]],
			|acc, c|
				if c == 9 or c == 10 or c == 11 or c == 12 or c == 13 {
					acc.append([])
				} else {
					match acc.last() {
						Ok(cur) => acc.drop_last(1).append(cur.append(c))
						Err(_) => [[c]]
					}
				},
		)

	# ---------------------------------------------------------------------
	# Small parsers
	# ---------------------------------------------------------------------

	## `emoji.replace(/^:|:$/g, '')`
	strip_emoji_colons : Str -> Str
	strip_emoji_colons = |emoji| emoji.drop_prefix(":").drop_suffix(":")

	## State-dir `.env` loader: lines matching /^(\w+)=(.*)$/.
	parse_env_file : Str -> List((Str, Str))
	parse_env_file = |content|
		content.split_on("\n").keep_oks(|line| {
			{ before, after } = line.split_first("=") ? |_| NoMatch
			key_ok = !before.is_empty() and before.to_utf8().all(is_word_byte)
			if key_ok and !after.contains("\r") Ok((before, after)) else Err(NoMatch)
		})

	is_word_byte : U8 -> Bool
	is_word_byte = |c| (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_'
}

# --- system events (inbound.test.ts) ---------------------------------------

expect {
	allow = Inbound.parse_system_allowlist("")
	["system_join_channel", "system_leave_channel", "system_add_to_channel", "system_header_change"].all(|t| Inbound.is_suppressed_system_post(t, allow))
}

expect {
	# regular chat posts are never suppressed, custom types pass through too
	allow = Inbound.parse_system_allowlist("")
	!Inbound.is_suppressed_system_post("", allow) and !Inbound.is_suppressed_system_post("custom_matterpoll", allow)
}

expect {
	allow = Inbound.parse_system_allowlist("all")
	!Inbound.is_suppressed_system_post("system_join_channel", allow) and !Inbound.is_suppressed_system_post("system_channel_deleted", allow)
}

expect {
	allow = Inbound.parse_system_allowlist("system_join_channel, System_Leave_Channel")
	!Inbound.is_suppressed_system_post("system_join_channel", allow)
	and !Inbound.is_suppressed_system_post("SYSTEM_LEAVE_CHANNEL", allow)
	and Inbound.is_suppressed_system_post("system_add_to_channel", allow)
}

expect {
	# blank/whitespace specs are deny-all, never "all"
	["", "  ", ",,"].all(|spec| {
		allow = Inbound.parse_system_allowlist(spec)
		allow != All and Inbound.is_suppressed_system_post("system_join_channel", allow)
	})
}

# --- inbound prefix ---------------------------------------------------------

expect {
	msg = "today I recorded a memo [file: /agents/myagent/incoming/x.m4a]"
	["", "   ", "\n\t"].all(|prefix| Inbound.apply_inbound_prefix(msg, prefix) == msg)
	and Inbound.apply_inbound_prefix("", "") == ""
}

expect Inbound.apply_inbound_prefix("the memo", "Follow the spec.") == "Follow the spec.\n\nthe memo"
expect Inbound.apply_inbound_prefix("  the memo  ", "  Follow the spec.  ") == "Follow the spec.\n\n  the memo  "

# --- formatChannelPosts -----------------------------------------------------

expect {
	posts = [
		{ ..Post.mk("b", 1751558400000, "u2"), message: "the later one" },
		{ ..Post.mk("a", 1751554800000, "u1"), message: "the earlier one" },
	]
	out = Inbound.format_channel_posts(posts, Dict.from_list([("u1", "alice"), ("u2", "bot")]))
	out == "[2025-07-03 15:00] alice: the earlier one\n[2025-07-03 16:00] bot: the later one"
}

expect Inbound.format_channel_posts([], Dict.empty()) == "(no messages found)"

expect {
	out = Inbound.format_channel_posts([{ ..Post.mk("x", 1751554800000, "abcdefghijkl"), message: "" }], Dict.empty())
	out.contains("user:abcdefgh") and out.contains("(no text / attachment)")
}

expect Inbound.collapse_newlines("a\n\nb") == "a b"
expect Inbound.collapse_newlines("  line one  \n   \n  line two\n") == "line one line two"
expect Inbound.collapse_newlines("no newline  ") == "no newline"

expect Inbound.iso8601(1751554800000) == "2025-07-03T15:00:00.000Z"
expect Inbound.iso8601(0) == "1970-01-01T00:00:00.000Z"
expect Inbound.iso8601(951782400123) == "2000-02-29T00:00:00.123Z"

# --- permission verdict -----------------------------------------------------

expect Inbound.parse_permission_verdict("yes abcde") == Ok({ request_id: "abcde", behavior: "allow" })
expect Inbound.parse_permission_verdict("  N  QWERT \n") == Ok({ request_id: "qwert", behavior: "deny" })
expect Inbound.parse_permission_verdict("y\tzzzzz") == Ok({ request_id: "zzzzz", behavior: "allow" })
expect Inbound.parse_permission_verdict("yes hello") == Err(NoMatch) # contains 'l'
expect Inbound.parse_permission_verdict("yes abcdef") == Err(NoMatch)
expect Inbound.parse_permission_verdict("yep abcde") == Err(NoMatch)
expect Inbound.parse_permission_verdict("yes abcde please") == Err(NoMatch)

# --- small parsers ----------------------------------------------------------

expect Inbound.strip_emoji_colons(":bookmark:") == "bookmark"
expect Inbound.strip_emoji_colons("white_check_mark") == "white_check_mark"
expect Inbound.strip_emoji_colons(":") == ""

expect Inbound.parse_env_file("A=1\nBAD LINE\nMATTERMOST_URL=http://mm.example:8065\n=x\nK=v=w\nCR=x\r") == [("A", "1"), ("MATTERMOST_URL", "http://mm.example:8065"), ("K", "v=w")]
