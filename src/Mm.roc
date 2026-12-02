import pf.Http
import http.Request
import http.Method
import mcp.JsonValue
import J
import Post

## Mattermost REST calls (the REST half of mattermost.ts). Every call sends
## `Authorization: Bearer <token>`. Failures are `Err(message)` with the
## reference's wording, e.g. "Failed to post message: 403 {...}".
Mm :: [].{
	timeout_ms : U64
	timeout_ms = 15_000

	send! : { url : Str, token : Str }, Method, Str, [NoBody, Json(Str)] => Try({ status : U16, body : Str }, Str)
	send! = |cfg, method, path, body| {
		base = Request.from_method(method)
			.with_uri("${cfg.url}${path}")
			.add_header("Authorization", "Bearer ${cfg.token}")
			.with_timeout(TimeoutMilliseconds(timeout_ms))
		req = match body {
			NoBody => base
			Json(text) => base.add_header("Content-Type", "application/json").with_body(text.to_utf8())
		}
		match Http.send!(req, {}) {
			Ok(res) => Ok({ status: res.status(), body: Str.from_utf8_lossy(res.body()) })
			Err(HttpErr(Other(detail))) => Err("request to ${path} failed: ${Str.from_utf8_lossy(detail)}")
			Err(HttpErr(e)) => Err("request to ${path} failed: ${Str.inspect(e)}")
			Err(InvalidUrl(_)) => Err("invalid URL: ${cfg.url}${path}")
			Err(Interrupted) => Err("request to ${path} interrupted")
		}
	}

	## Non-2xx -> Err("<what>: <status> <body>"); else the parsed JSON body.
	call! : { url : Str, token : Str }, Method, Str, [NoBody, Json(Str)], Str => Try(JsonValue, Str)
	call! = |cfg, method, path, body, what| {
		res = send!(cfg, method, path, body)?
		if res.status < 200 or res.status >= 300 {
			Err("${what}: ${res.status.to_str()} ${res.body}")
		} else {
			Ok(J.parse(res.body) ?? Null)
		}
	}

	get_bot_user_id! : { url : Str, token : Str } => Try(Str, Str)
	get_bot_user_id! = |cfg| {
		me = call!(cfg, GET, "/api/v4/users/me", NoBody, "Failed to fetch bot user")?
		id = J.str(me, "id")
		if id.is_empty() Err("Failed to fetch bot user: response had no id") else Ok(id)
	}

	post_message! : { url : Str, token : Str }, Str, Str => Try({}, Str)
	post_message! = |cfg, channel_id, message| {
		body = J.encode(J.obj([("channel_id", J.string(channel_id)), ("message", J.string(message))]))
		_ = call!(cfg, POST, "/api/v4/posts", Json(body), "Failed to post message")?
		Ok({})
	}

	add_reaction! : { url : Str, token : Str }, Str, Str, Str => Try({}, Str)
	add_reaction! = |cfg, bot_user_id, post_id, emoji_name| {
		body = J.encode(J.obj([("user_id", J.string(bot_user_id)), ("post_id", J.string(post_id)), ("emoji_name", J.string(emoji_name))]))
		_ = call!(cfg, POST, "/api/v4/reactions", Json(body), "Failed to add reaction")?
		Ok({})
	}

	## Newest-first, like the API.
	get_channel_posts! : { url : Str, token : Str }, Str, U64 => Try(List(Post), Str)
	get_channel_posts! = |cfg, channel_id, per_page| {
		page = call!(cfg, GET, "/api/v4/channels/${channel_id}/posts?per_page=${per_page.to_str()}", NoBody, "Failed to fetch posts")?
		Ok(Post.from_page(page))
	}

	get_team_id! : { url : Str, token : Str }, Str => Try(Str, Str)
	get_team_id! = |cfg, channel_id| {
		ch = call!(cfg, GET, "/api/v4/channels/${channel_id}", NoBody, "Failed to fetch channel")?
		Ok(J.str(ch, "team_id"))
	}

	search_channel_posts! : { url : Str, token : Str }, Str, Str, Str => Try(List(Post), Str)
	search_channel_posts! = |cfg, team_id, channel_id, terms| {
		body = J.encode(J.obj([("terms", J.string(terms)), ("is_or_search", J.bool(Bool.False))]))
		page = call!(cfg, POST, "/api/v4/teams/${team_id}/posts/search", Json(body), "Failed to search posts")?
		Ok(Post.from_page(page).keep_if(|p| p.channel_id == channel_id))
	}

	## Best-effort: any failure is an empty map.
	resolve_usernames! : { url : Str, token : Str }, List(Str) => Dict(Str, Str)
	resolve_usernames! = |cfg, user_ids| {
		ids = Set.from_list(user_ids.keep_if(|id| !id.is_empty())).to_list()
		if ids.is_empty() {
			Dict.empty()
		} else {
			match call!(cfg, POST, "/api/v4/users/ids", Json(J.encode(Array(ids.map(J.string)))), "Failed to resolve users") {
				Ok(Array(users)) => Dict.from_list(users.map(|u| (J.str(u, "id"), J.str(u, "username"))))
				_ => Dict.empty()
			}
		}
	}

	## Best-effort typing indicator; errors are swallowed.
	send_typing! : { url : Str, token : Str }, Str, Str => {}
	send_typing! = |cfg, bot_user_id, channel_id| {
		_ = send!(cfg, POST, "/api/v4/users/${bot_user_id}/typing", Json(J.encode(J.obj([("channel_id", J.string(channel_id))]))))
		{}
	}
}
