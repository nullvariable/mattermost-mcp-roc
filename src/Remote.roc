import mcp.JsonValue
import Tsnet
import Mcp

## The remote MCP endpoint behind `tailscale serve` (mcpListener in
## tailscale-runtime.ts), pure half: HTTP/1.1 framing, the LocalAPI response
## parser, and the Streamable HTTP routing decisions. Every request is
## authenticated (by the shell, through WhoIs) before `route` sees it.
##
## The roc-mcp-sdk StreamableHttp module is a stub in 0.0.3, so this is
## hand-rolled. Responses are single JSON bodies; server-initiated
## notifications go to the session's GET event stream.
Remote :: [].{
	max_body : U64
	max_body = 1_048_576

	max_sessions : U64
	max_sessions = 128

	max_header_lines : U64
	max_header_lines = 100

	Session : { id : Str, device_id : Str, has_stream : Bool }

	Head : { method : Str, target : Str, headers : List((Str, Str)) }

	# ---------------------------------------------------------------------
	# HTTP/1.1 request framing
	# ---------------------------------------------------------------------

	## `GET /mcp HTTP/1.1` -> method and target.
	parse_request_line : Str -> Try({ method : Str, target : Str }, [BadRequest])
	parse_request_line = |line|
		match line.trim_end().split_on(" ") {
			[method, target, version] if version.starts_with("HTTP/1.") and !method.is_empty() and target.starts_with("/") => Ok({ method, target })
			_ => Err(BadRequest)
		}

	## `Name: value` -> lower-cased name, trimmed value.
	parse_header_line : Str -> Try((Str, Str), [BadRequest])
	parse_header_line = |line|
		match line.trim_end().split_first(":") {
			Ok(parts) if !parts.before.is_empty() and !parts.before.contains(" ") => Ok((parts.before.with_ascii_lowercased(), parts.after.trim()))
			_ => Err(BadRequest)
		}

	header : List((Str, Str)), Str -> [None, Value(Str)]
	header = |headers, name| {
		values = headers.keep_if(|(k, _)| k == name).map(|(_, v)| v)
		if values.is_empty() None else Value(Str.join_with(values, ", "))
	}

	BodyFraming : [NoBody, Length(U64), Chunked, Invalid]

	body_framing : List((Str, Str)) -> Remote.BodyFraming
	body_framing = |headers|
		match (header(headers, "transfer-encoding"), header(headers, "content-length")) {
			(Value(te), None) => if te.with_ascii_lowercased() == "chunked" Chunked else Invalid
			(Value(_), Value(_)) => Invalid
			(None, Value(len)) =>
				match U64.from_str(len) {
					Ok(n) => Length(n)
					Err(_) => Invalid
				}
			(None, None) => NoBody
		}

	## A chunk-size line: hex digits, optional `;extensions`.
	parse_chunk_size : Str -> Try(U64, [BadChunk])
	parse_chunk_size = |line| {
		digits = (line.split_first(";").map_ok(|p| p.before) ?? line).trim()
		bytes = digits.to_utf8()
		if bytes.is_empty() or bytes.len() > 15 {
			return Err(BadChunk)
		}
		var $acc = 0
		for c in bytes {
			v = hex_value(c) ? |_| BadChunk
			$acc = $acc * 16 + v
		}
		Ok($acc)
	}

	hex_value : U8 -> Try(U64, [NotHex])
	hex_value = |c|
		if c >= '0' and c <= '9' {
			Ok((c - '0').to_u64())
		} else if c >= 'a' and c <= 'f' {
			Ok((c - 'a' + 10).to_u64())
		} else if c >= 'A' and c <= 'F' {
			Ok((c - 'A' + 10).to_u64())
		} else {
			Err(NotHex)
		}

	Response : { status : U16, headers : List((Str, Str)), body : Str }

	text_response : U16, Str -> Remote.Response
	text_response = |status, body| { status, headers: [("Content-Type", "text/plain")], body }

	json_response : U16, Str -> Remote.Response
	json_response = |status, body| { status, headers: [("Content-Type", "application/json")], body }

	encode_response : Remote.Response -> List(U8)
	encode_response = |res| {
		lines = res.headers.map(|(k, v)| "${k}: ${v}\r\n")
		"HTTP/1.1 ${res.status.to_str()} ${reason(res.status)}\r\n${Str.join_with(lines, "")}Content-Length: ${res.body.to_utf8().len().to_str()}\r\nConnection: close\r\n\r\n${res.body}".to_utf8()
	}

	## The head of an open event stream: no length, ends when the socket does.
	stream_head : Str
	stream_head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\n\r\n"

	sse_event : Str -> Str
	sse_event = |json| "event: message\ndata: ${json}\n\n"

	reason : U16 -> Str
	reason = |status|
		match status {
			200 => "OK"
			202 => "Accepted"
			400 => "Bad Request"
			403 => "Forbidden"
			404 => "Not Found"
			405 => "Method Not Allowed"
			406 => "Not Acceptable"
			409 => "Conflict"
			413 => "Payload Too Large"
			415 => "Unsupported Media Type"
			500 => "Internal Server Error"
			503 => "Service Unavailable"
			_ => "Status"
		}

	# ---------------------------------------------------------------------
	# LocalAPI client framing (HTTP/1.0 over the child's Unix socket)
	# ---------------------------------------------------------------------

	## HTTP/1.0 so the response is close-delimited; chunked is still decoded.
	localapi_request : Str -> Str
	localapi_request = |path| "GET ${path} HTTP/1.0\r\nHost: local-tailscaled.sock\r\n\r\n"

	parse_response : List(U8) -> Try({ status : U16, body : List(U8) }, [BadResponse])
	parse_response = |bytes| {
		{ before, after } = split_on_bytes(bytes, "\r\n\r\n".to_utf8()) ? |_| BadResponse
		head_lines = Str.from_utf8_lossy(before).split_on("\r\n")
		status_line = head_lines.first() ? |_| BadResponse
		status = match status_line.split_on(" ") {
			[version, code, ..] if version.starts_with("HTTP/1.") => U16.from_str(code) ? |_| BadResponse
			_ => return Err(BadResponse)
		}
		headers = head_lines.drop_first(1).keep_oks(parse_header_line)
		body = match body_framing(headers) {
			Chunked => decode_chunked(after) ? |_| BadResponse
			Length(n) => if after.len() < n return Err(BadResponse) else after.take_first(n)
			NoBody => after
			Invalid => return Err(BadResponse)
		}
		Ok({ status, body })
	}

	decode_chunked : List(U8) -> Try(List(U8), [BadChunk])
	decode_chunked = |bytes| {
		var $rest = bytes
		var $out = []
		var $done = Bool.False
		while !$done {
			{ before, after } = split_on_bytes($rest, "\r\n".to_utf8()) ? |_| BadChunk
			size = parse_chunk_size(Str.from_utf8_lossy(before))?
			if size == 0 {
				$done = Bool.True
			} else {
				if after.len() < size + 2 {
					return Err(BadChunk)
				}
				$out = $out.concat(after.take_first(size))
				$rest = after.drop_first(size + 2)
			}
		}
		Ok($out)
	}

	split_on_bytes : List(U8), List(U8) -> Try({ before : List(U8), after : List(U8) }, [NotFound])
	split_on_bytes = |bytes, sep| {
		n = sep.len()
		if bytes.len() < n {
			return Err(NotFound)
		}
		var $i = 0
		while $i + n <= bytes.len() {
			if bytes.sublist({ start: $i, len: n }) == sep {
				return Ok({ before: bytes.take_first($i), after: bytes.drop_first($i + n) })
			}
			$i = $i + 1
		}
		Err(NotFound)
	}

	# ---------------------------------------------------------------------
	# Streamable HTTP routing
	# ---------------------------------------------------------------------

	Route : [
		Refuse(Remote.Response),
		NewSession,
		Post(Str),
		OpenStream(Str),
		CloseSession(Str),
	]

	## Order follows the reference: identity first (403), then path (404),
	## then browser Origin (403), then session ownership (404, so a stolen
	## session id is useless from another device), then method and caps.
	route : Remote.Head, [Identified(Tsnet.Identity), Denied], List(Remote.Session) -> Remote.Route
	route = |head, auth, sessions| {
		identity = match auth {
			Identified(i) => i
			Denied => return Refuse(text_response(403, "Forbidden"))
		}
		path = head.target.split_first("?").map_ok(|p| p.before) ?? head.target
		if path != "/mcp" {
			return Refuse(text_response(404, "Not found"))
		}
		if header(head.headers, "origin") != None {
			return Refuse(text_response(403, "Forbidden"))
		}
		match header(head.headers, "mcp-session-id") {
			Value(sid) => {
				session = match sessions.find_first(|s| s.id == sid) {
					Ok(s) if s.device_id == identity.id => s
					_ => return Refuse(text_response(404, "Unknown session"))
				}
				match head.method {
					"POST" => Post(sid)
					"GET" =>
						if !accepts(head.headers, "text/event-stream") {
							Refuse(text_response(406, "Not Acceptable: client must accept text/event-stream"))
						} else if session.has_stream {
							Refuse(text_response(409, "Conflict: only one event stream per session"))
						} else {
							OpenStream(sid)
						}
					"DELETE" => CloseSession(sid)
					_ => Refuse(text_response(405, "Method not allowed"))
				}
			}
			None =>
				if head.method != "POST" {
					Refuse(text_response(400, "Session required"))
				} else if sessions.len() >= max_sessions {
					Refuse(text_response(503, "Too many sessions"))
				} else {
					NewSession
				}
		}
	}

	accepts : List((Str, Str)), Str -> Bool
	accepts = |headers, media|
		match header(headers, "accept") {
			Value(v) => v.with_ascii_lowercased().contains(media) or v.contains("*/*")
			None => Bool.False
		}

	## What a POST body asks for, before the shell runs any handler.
	PostPlan : [
		Reject(Remote.Response),
		Initialize(JsonValue, JsonValue),
		Dispatch([Request(JsonValue, Str, JsonValue), Notification(Str, JsonValue), Response]),
	]

	plan_post : Remote.Head, Str, [Fresh, Existing] -> Remote.PostPlan
	plan_post = |head, body, session| {
		content_type = match header(head.headers, "content-type") {
			Value(v) => v.with_ascii_lowercased()
			None => ""
		}
		if !content_type.starts_with("application/json") {
			return Reject(text_response(415, "Unsupported Media Type: Content-Type must be application/json"))
		}
		if !accepts(head.headers, "application/json") or !accepts(head.headers, "text/event-stream") {
			return Reject(text_response(406, "Not Acceptable: client must accept both application/json and text/event-stream"))
		}
		match (Mcp.parse_line(body), session) {
			(ParseError, _) => Reject(json_response(400, Mcp.error(Null, -32700, "Parse error")))
			(InvalidRequest(id), _) => Reject(json_response(400, Mcp.error(id, -32600, "Invalid Request")))
			(Request(id, "initialize", params), Fresh) => Initialize(id, params)
			(Request(id, "initialize", _), Existing) => Reject(json_response(400, Mcp.error(id, -32600, "Invalid Request: Server already initialized")))
			(_, Fresh) => Reject(json_response(400, Mcp.error(Null, -32000, "Bad Request: Server not initialized")))
			(Request(id, method, params), Existing) => Dispatch(Request(id, method, params))
			(Notification(method, params), Existing) => Dispatch(Notification(method, params))
			(Response, Existing) => Dispatch(Response)
		}
	}

	## 128 random bits as a UUID-shaped session id (not a credential:
	## sessions are bound to the caller's stable device id).
	session_id : U64, U64 -> Str
	session_id = |hi, lo| {
		h = hex64(hi)
		l = hex64(lo)
		cut = |s, start, len| Str.from_utf8_lossy(s.to_utf8().sublist({ start, len }))
		"${cut(h, 0, 8)}-${cut(h, 8, 4)}-${cut(h, 12, 4)}-${cut(l, 0, 4)}-${cut(l, 4, 12)}"
	}

	hex64 : U64 -> Str
	hex64 = |n| {
		digits = "0123456789abcdef".to_utf8()
		var $n = n
		var $out = []
		for _ in List.repeat(0, 16) {
			$out = $out.prepend(digits.get($n % 16) ?? '0')
			$n = $n // 16
		}
		Str.from_utf8_lossy($out)
	}
}

# --- framing ------------------------------------------------------------------

expect Remote.parse_request_line("POST /mcp HTTP/1.1\r") == Ok({ method: "POST", target: "/mcp" })
expect Remote.parse_request_line("GET /mcp?x=1 HTTP/1.0") == Ok({ method: "GET", target: "/mcp?x=1" })
expect ["", "GET", "GET /mcp", "GET mcp HTTP/1.1", "GET /mcp HTTP/2", "GET  /mcp HTTP/1.1"].all(|l| Remote.parse_request_line(l).is_err())
expect Remote.parse_header_line("X-Forwarded-For:  100.64.0.10 \r") == Ok(("x-forwarded-for", "100.64.0.10"))
expect Remote.parse_header_line("no colon").is_err()
expect Remote.parse_header_line("Bad Name: x").is_err()
expect Remote.body_framing([("content-length", "12")]) == Length(12)
expect Remote.body_framing([("transfer-encoding", "chunked")]) == Chunked
expect Remote.body_framing([]) == NoBody
expect Remote.body_framing([("content-length", "-1")]) == Invalid
expect Remote.body_framing([("content-length", "3"), ("transfer-encoding", "chunked")]) == Invalid
expect Remote.body_framing([("transfer-encoding", "gzip")]) == Invalid
expect Remote.parse_chunk_size("1a") == Ok(26)
expect Remote.parse_chunk_size("FF;ext=1") == Ok(255)
expect Remote.parse_chunk_size("zz").is_err()
expect Remote.parse_chunk_size("").is_err()
expect
	Str.from_utf8_lossy(Remote.encode_response(Remote.text_response(403, "Forbidden")))
	== "HTTP/1.1 403 Forbidden\r\nContent-Type: text/plain\r\nContent-Length: 9\r\nConnection: close\r\n\r\nForbidden"
expect Remote.sse_event("{}") == "event: message\ndata: {}\n\n"

# --- LocalAPI responses -------------------------------------------------------

expect Remote.parse_response("HTTP/1.0 200 OK\r\nContent-Type: application/json\r\n\r\n{\"a\":1}".to_utf8()) == Ok({ status: 200, body: "{\"a\":1}".to_utf8() })
expect Remote.parse_response("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nhixx".to_utf8()) == Ok({ status: 200, body: "hi".to_utf8() })
expect Remote.parse_response("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n".to_utf8()) == Ok({ status: 200, body: "abcde".to_utf8() })
expect Remote.parse_response("HTTP/1.1 404 Not Found\r\n\r\nno".to_utf8()).map_ok(|r| r.status) == Ok(404)
expect Remote.parse_response("garbage".to_utf8()).is_err()
expect Remote.parse_response("HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nshort".to_utf8()).is_err()
expect Remote.parse_response("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n9\r\nabc".to_utf8()).is_err()
expect Remote.localapi_request("/localapi/v0/status") == "GET /localapi/v0/status HTTP/1.0\r\nHost: local-tailscaled.sock\r\n\r\n"

# --- routing: accept/refuse with fake identities --------------------------------

me : Tsnet.Identity
me = { id: "node-one", device: "agent-box", login: None, tags: ["tag:agents"] }

post_head : List((Str, Str)) -> Remote.Head
post_head = |extra| { method: "POST", target: "/mcp", headers: [("content-type", "application/json"), ("accept", "application/json, text/event-stream")].concat(extra) }

owned : List(Remote.Session)
owned = [{ id: "s1", device_id: "node-one", has_stream: Bool.False }, { id: "s2", device_id: "node-two", has_stream: Bool.False }, { id: "s3", device_id: "node-one", has_stream: Bool.True }]

status_of : Remote.Route -> U16
status_of = |r|
	match r {
		Refuse(res) => res.status
		_ => 0
	}

expect status_of(Remote.route(post_head([]), Denied, [])) == 403 # unknown or disallowed identity
expect Remote.route(post_head([]), Identified(me), []) == NewSession
expect status_of(Remote.route({ ..post_head([]), target: "/other" }, Identified(me), [])) == 404
expect status_of(Remote.route({ ..post_head([]), target: "/" }, Identified(me), [])) == 404
expect Remote.route({ ..post_head([]), target: "/mcp?debug=1" }, Identified(me), []) == NewSession
expect status_of(Remote.route(post_head([("origin", "https://evil.example.invalid")]), Identified(me), [])) == 403
# a denied caller learns nothing about paths
expect status_of(Remote.route({ ..post_head([]), target: "/other" }, Denied, [])) == 403
expect Remote.route(post_head([("mcp-session-id", "s1")]), Identified(me), owned) == Post("s1")
# session bound to another device, or unknown: 404
expect status_of(Remote.route(post_head([("mcp-session-id", "s2")]), Identified(me), owned)) == 404
expect status_of(Remote.route(post_head([("mcp-session-id", "nope")]), Identified(me), owned)) == 404
expect status_of(Remote.route({ ..post_head([]), method: "GET" }, Identified(me), owned)) == 400
expect Remote.route({ method: "GET", target: "/mcp", headers: [("mcp-session-id", "s1"), ("accept", "text/event-stream")] }, Identified(me), owned) == OpenStream("s1")
expect status_of(Remote.route({ method: "GET", target: "/mcp", headers: [("mcp-session-id", "s3"), ("accept", "text/event-stream")] }, Identified(me), owned)) == 409
expect status_of(Remote.route({ method: "GET", target: "/mcp", headers: [("mcp-session-id", "s1"), ("accept", "application/json")] }, Identified(me), owned)) == 406
expect Remote.route({ method: "DELETE", target: "/mcp", headers: [("mcp-session-id", "s1")] }, Identified(me), owned) == CloseSession("s1")
expect status_of(Remote.route({ method: "PUT", target: "/mcp", headers: [("mcp-session-id", "s1")] }, Identified(me), owned)) == 405
expect {
	full = List.repeat({ id: "x", device_id: "node-x", has_stream: Bool.False }, 128)
	status_of(Remote.route(post_head([]), Identified(me), full)) == 503
}

# --- POST bodies ------------------------------------------------------------------

plan_status : Remote.PostPlan -> U16
plan_status = |p|
	match p {
		Reject(res) => res.status
		_ => 0
	}

init_body : Str
init_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-03-26\"}}"

expect
	match Remote.plan_post(post_head([]), init_body, Fresh) {
		Initialize(Number("1"), _) => Bool.True
		_ => Bool.False
	}
expect plan_status(Remote.plan_post(post_head([]), init_body, Existing)) == 400
expect plan_status(Remote.plan_post(post_head([]), "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}", Fresh)) == 400
expect Remote.plan_post(post_head([]), "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}", Existing) == Dispatch(Request(Number("2"), "tools/list", Null))
expect Remote.plan_post(post_head([]), "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}", Existing) == Dispatch(Notification("notifications/initialized", Null))
expect plan_status(Remote.plan_post(post_head([]), "not json", Existing)) == 400
expect plan_status(Remote.plan_post({ ..post_head([]), headers: [("accept", "application/json, text/event-stream")] }, init_body, Fresh)) == 415
expect plan_status(Remote.plan_post({ ..post_head([]), headers: [("content-type", "application/json"), ("accept", "application/json")] }, init_body, Fresh)) == 406

expect Remote.session_id(0x0123456789abcdef, 0xfedcba9876543210) == "01234567-89ab-cdef-fedc-ba9876543210"
