import mcp.JsonValue
import J
import Inbound

## Hand-rolled MCP over stdio: JSON-RPC 2.0, one JSON object per line. Pure:
## parsing, the tool catalogue, argument checks, and result/notification
## encoding. The effectful tool bodies live in main.roc.
Mcp :: [].{
	server_name : Str
	server_name = "mattermost"

	server_version : Str
	server_version = "0.1.0"

	## Used only if the client's initialize omits protocolVersion.
	fallback_protocol_version : Str
	fallback_protocol_version = "2025-06-18"

	instructions : Str
	instructions =
		\\Messages arrive from Mattermost as <channel source="mattermost" channel_id="..." post_id="..." username="..." ts="...">.
		\\
		\\Tools available:
		\\
		\\- **reply**: respond to an inbound message in its channel. Pass the channel_id from the inbound event meta. Do NOT set root_id (no threading).
		\\- **post**: proactively post a new message to this server's default channel (the one this MCP server is configured for). Use when you have something to say without an inbound message — e.g., after a heartbeat-triggered task completes, or when the user invokes you from the terminal without a chat context.
		\\- **react**: add an emoji reaction to an inbound post. Use to silently acknowledge an action (e.g. "bookmark" after saving a link) without posting a reply.
		\\- **history**: read recent messages from this channel to recall earlier conversation (your live context resets periodically, so use this to look back).
		\\- **search**: keyword-search this channel's history to find when something was discussed.
		\\
		\\If you have nothing meaningful to say, do NOT call either tool — stay silent. Empty messages are rejected. Don't reply to human-to-human conversation that isn't directed at you, and don't confirm successful actions when no confirmation is needed.
		\\
		\\Refer to your CLAUDE.md for domain-specific instructions on how to handle messages.

	# ---------------------------------------------------------------------
	# Inbound messages
	# ---------------------------------------------------------------------

	## Classify one stdin line.
	parse_line : Str -> [Request(JsonValue, Str, JsonValue), Notification(Str, JsonValue), Response, ParseError, InvalidRequest(JsonValue)]
	parse_line = |line|
		match J.parse(line) {
			Err(_) => ParseError
			Ok(msg) =>
				match msg {
					Object(_) => {
						params = msg.get_or_null("params")
						match (msg.get("method"), msg.get("id")) {
							(Ok(String(method)), Ok(id)) => Request(id, method, params)
							(Ok(String(method)), Err(_)) => Notification(method, params)
							(Err(_), Ok(_)) if msg.get("result").is_ok() or msg.get("error").is_ok() => Response
							(_, Ok(id)) => InvalidRequest(id)
							_ => InvalidRequest(Null)
						}
					}
					_ => InvalidRequest(Null)
				}
		}

	# ---------------------------------------------------------------------
	# Outbound encoding
	# ---------------------------------------------------------------------

	result : JsonValue, JsonValue -> Str
	result = |id, res| J.encode(J.obj([("jsonrpc", J.string("2.0")), ("id", id), ("result", res)]))

	error : JsonValue, I64, Str -> Str
	error = |id, code, message|
		J.encode(J.obj([
			("jsonrpc", J.string("2.0")),
			("id", id),
			("error", J.obj([("code", J.int_value(code)), ("message", J.string(message))])),
		]))

	notification : Str, JsonValue -> Str
	notification = |method, params| J.encode(J.obj([("jsonrpc", J.string("2.0")), ("method", J.string(method)), ("params", params)]))

	initialize_result : JsonValue -> JsonValue
	initialize_result = |params| {
		version = match params.get("protocolVersion") {
			Ok(String(v)) => v
			_ => fallback_protocol_version
		}
		J.obj([
			("protocolVersion", J.string(version)),
			(
				"capabilities",
				J.obj([
					("tools", J.obj([])),
					("experimental", J.obj([("claude/channel", J.obj([])), ("claude/channel/permission", J.obj([]))])),
				]),
			),
			("serverInfo", J.obj([("name", J.string(server_name)), ("version", J.string(server_version))])),
			("instructions", J.string(instructions)),
		])
	}

	text_result : Str, Bool -> JsonValue
	text_result = |text, is_error|
		J.obj([
			("content", Array([J.obj([("type", J.string("text")), ("text", J.string(text))])])),
			("isError", J.bool(is_error)),
		])

	empty_text_error : Str -> JsonValue
	empty_text_error = |tool| text_result("error: ${tool} text is empty. Do not call the ${tool} tool with empty text — stay silent instead.", Bool.True)

	channel_notification : { content : Str, channel_id : Str, post_id : Str, user_id : Str, username : Str, ts : Str } -> Str
	channel_notification = |n|
		notification(
			"notifications/claude/channel",
			J.obj([
				("content", J.string(n.content)),
				(
					"meta",
					J.obj([
						("channel_id", J.string(n.channel_id)),
						("post_id", J.string(n.post_id)),
						("user_id", J.string(n.user_id)),
						("username", J.string(n.username)),
						("ts", J.string(n.ts)),
					]),
				),
			]),
		)

	permission_notification : { request_id : Str, behavior : Str } -> Str
	permission_notification = |v|
		notification(
			"notifications/claude/channel/permission",
			J.obj([("request_id", J.string(v.request_id)), ("behavior", J.string(v.behavior))]),
		)

	## The channel prompt for `notifications/claude/channel/permission_request`.
	## All four params must be strings (the reference validates with zod).
	permission_prompt : JsonValue -> Try(Str, [BadParams])
	permission_prompt = |params|
		match (params.get("request_id"), params.get("tool_name"), params.get("description"), params.get("input_preview")) {
			(Ok(String(id)), Ok(String(tool_name)), Ok(String(desc)), Ok(String(_))) =>
				Ok("🔒 Claude wants to run **${tool_name}**: ${desc}\n\nReply `yes ${id}` or `no ${id}`")
			_ => Err(BadParams)
		}

	# ---------------------------------------------------------------------
	# Tools
	# ---------------------------------------------------------------------

	prop : Str, Str -> (Str, JsonValue)
	prop = |type, description| (type, J.obj([("type", J.string(type)), ("description", J.string(description))]))

	tool_def : Str, Str, List((Str, (Str, JsonValue))), List(Str) -> JsonValue
	tool_def = |name, description, props, required| {
		schema_props = J.obj(props.map(|(key, (_, schema))| (key, schema)))
		base = [("type", J.string("object")), ("properties", schema_props)]
		schema = if required.is_empty() base else base.append(("required", Array(required.map(J.string))))
		J.obj([("name", J.string(name)), ("description", J.string(description)), ("inputSchema", J.obj(schema))])
	}

	tools_list : JsonValue
	tools_list =
		J.obj([
			(
				"tools",
				Array([
					tool_def(
						"reply",
						"Respond to an inbound Mattermost message in its channel. Use when you have a channel_id from an inbound event.",
						[("channel_id", prop("string", "Channel to reply in (from inbound event meta)")), ("text", prop("string", "Message text to send"))],
						["channel_id", "text"],
					),
					tool_def(
						"post",
						"Proactively post a new message to this server's default channel. Use when you have something to say without an inbound message context — e.g., heartbeat-triggered task completion, or terminal-invoked tasks. No channel_id needed.",
						[("text", prop("string", "Message text to send"))],
						["text"],
					),
					tool_def(
						"react",
						"Add an emoji reaction to an inbound Mattermost post. Use to acknowledge a message silently instead of replying. Pass the post_id from the inbound event meta and an emoji name (e.g. \"bookmark\", \"white_check_mark\") without colons.",
						[("post_id", prop("string", "Post to react to (from inbound event meta)")), ("emoji", prop("string", "Emoji name without colons, e.g. \"bookmark\""))],
						["post_id", "emoji"],
					),
					tool_def(
						"history",
						"Read recent messages from this channel's history. Use to recall what was discussed earlier — your running chat context resets periodically, so this is how you look back over the conversation. Returns an oldest→newest transcript.",
						[("limit", prop("number", "How many recent messages to fetch (default 50, max 200)"))],
						[],
					),
					tool_def(
						"search",
						"Search this channel's history for past messages matching keywords. Use to find when something was discussed (e.g. \"dentist\", \"grocery list\"). Returns matching messages oldest→newest.",
						[("query", prop("string", "Search terms"))],
						["query"],
					),
				]),
			),
		])

	## Decide what a tools/call needs. `Done` answers without network I/O
	## (validation errors); the rest name the Mattermost call to make.
	plan_call : JsonValue -> [
			Reply(Str, Str),
			Post(Str),
			React(Str, Str),
			History(U64),
			Search(Str),
			Done(JsonValue),
			UnknownTool(Str),
		]
	plan_call = |params| {
		name = J.str(params, "name")
		args = params.get_or_null("arguments")
		text = J.str(args, "text")
		match name {
			"reply" => if text.trim().is_empty() Done(empty_text_error("reply")) else Reply(J.str(args, "channel_id"), text)
			"post" => if text.trim().is_empty() Done(empty_text_error("post")) else Post(text)
			"react" => {
				post_id = J.str(args, "post_id")
				emoji = J.str(args, "emoji")
				if post_id.is_empty() or emoji.is_empty() {
					Done(text_result("error: react requires both post_id and emoji", Bool.True))
				} else {
					React(post_id, Inbound.strip_emoji_colons(emoji))
				}
			}
			"history" => History(clamp_limit(args.get_or_null("limit")))
			"search" => {
				query = J.str(args, "query").trim()
				if query.is_empty() Done(text_result("error: search requires a non-empty query", Bool.True)) else Search(query)
			}
			_ => UnknownTool(name)
		}
	}

	## `Math.min(Math.max(Math.floor(limit ?? 50) || 50, 1), 200)`
	clamp_limit : JsonValue -> U64
	clamp_limit = |limit| {
		text = match limit {
			Number(t) => t
			String(t) => t.trim()
			_ => ""
		}
		whole = match text.split_first(".") {
			Ok(parts) => parts.before
			Err(_) => text
		}
		n = I64.from_str(whole) ?? 0
		floored = if text.starts_with("-") and whole != text n - 1 else n
		if floored == 0 {
			50
		} else if floored < 1 {
			1
		} else if floored > 200 {
			200
		} else {
			floored.to_u64_wrap()
		}
	}
}

expect Mcp.parse_line("not json") == ParseError
expect Mcp.parse_line("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}") == Notification("notifications/initialized", Null)
expect Mcp.parse_line("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/list\"}") == Request(Number("7"), "tools/list", Null)
expect Mcp.parse_line("{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"result\":{}}") == Response

expect Mcp.result(String("x"), J.obj([])) == "{\"jsonrpc\":\"2.0\",\"id\":\"x\",\"result\":{}}"
expect Mcp.error(Number("3"), -32601, "Method not found") == "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}"

expect {
	res = Mcp.initialize_result(J.parse("{\"protocolVersion\":\"2025-03-26\"}") ?? Null)
	J.str(res, "protocolVersion") == "2025-03-26"
	and J.str(res.get_or_null("serverInfo"), "name") == "mattermost"
	and J.encode(res.get_or_null("capabilities")) == "{\"tools\":{},\"experimental\":{\"claude/channel\":{},\"claude/channel/permission\":{}}}"
	and J.str(res, "instructions").contains("stay silent")
}

expect {
	names = J.list(Mcp.tools_list, "tools").map(|t| J.str(t, "name"))
	names == ["reply", "post", "react", "history", "search"]
}

expect {
	history = J.list(Mcp.tools_list, "tools").get(3) ?? Null
	J.encode(history.get_or_null("inputSchema")) == "{\"type\":\"object\",\"properties\":{\"limit\":{\"type\":\"number\",\"description\":\"How many recent messages to fetch (default 50, max 200)\"}}}"
}

call = |json| Mcp.plan_call(J.parse(json) ?? Null)

expect {
	match call("{\"name\":\"reply\",\"arguments\":{\"channel_id\":\"c\",\"text\":\"   \"}}") {
		Done(res) => J.encode(res) == "{\"content\":[{\"type\":\"text\",\"text\":\"error: reply text is empty. Do not call the reply tool with empty text — stay silent instead.\"}],\"isError\":true}"
		_ => Bool.False
	}
}
expect {
	match call("{\"name\":\"post\",\"arguments\":{}}") {
		Done(res) => J.encode(res).contains("error: post text is empty")
		_ => Bool.False
	}
}
expect call("{\"name\":\"reply\",\"arguments\":{\"channel_id\":\"c\",\"text\":\"hi\"}}") == Reply("c", "hi")
expect call("{\"name\":\"react\",\"arguments\":{\"post_id\":\"p\",\"emoji\":\":bookmark:\"}}") == React("p", "bookmark")
expect {
	match call("{\"name\":\"react\",\"arguments\":{\"post_id\":\"p\"}}") {
		Done(res) => J.encode(res).contains("react requires both post_id and emoji")
		_ => Bool.False
	}
}
expect call("{\"name\":\"history\",\"arguments\":{}}") == History(50)
expect call("{\"name\":\"history\"}") == History(50)
expect call("{\"name\":\"history\",\"arguments\":{\"limit\":500}}") == History(200)
expect call("{\"name\":\"history\",\"arguments\":{\"limit\":7.9}}") == History(7)
expect call("{\"name\":\"history\",\"arguments\":{\"limit\":-3}}") == History(1)
expect call("{\"name\":\"history\",\"arguments\":{\"limit\":0}}") == History(50)
expect call("{\"name\":\"search\",\"arguments\":{\"query\":\"  dentist \"}}") == Search("dentist")
expect {
	match call("{\"name\":\"search\",\"arguments\":{\"query\":\" \"}}") {
		Done(res) => J.encode(res).contains("search requires a non-empty query")
		_ => Bool.False
	}
}
expect call("{\"name\":\"nope\"}") == UnknownTool("nope")

expect Mcp.permission_prompt(J.parse("{\"request_id\":\"abcde\",\"tool_name\":\"Bash\",\"description\":\"run ls\",\"input_preview\":\"ls\"}") ?? Null) == Ok("🔒 Claude wants to run **Bash**: run ls\n\nReply `yes abcde` or `no abcde`")
expect Mcp.permission_prompt(J.parse("{\"request_id\":\"abcde\"}") ?? Null) == Err(BadParams)

expect Mcp.permission_notification({ request_id: "abcde", behavior: "allow" }) == "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/claude/channel/permission\",\"params\":{\"request_id\":\"abcde\",\"behavior\":\"allow\"}}"
