import mcp.JsonValue
import J

## A Mattermost post, as delivered in a websocket `posted` frame (where
## `data.post` is a JSON string) or inside a REST `{order, posts}` page.
## `post_type` is the wire `type` field: empty for chat, `system_*` for
## Mattermost-generated housekeeping posts.
Post := {
	id : Str,
	channel_id : Str,
	user_id : Str,
	message : Str,
	create_at : I64,
	root_id : Str,
	post_type : Str,
}.{
	is_eq : _

	from_json : JsonValue -> Try(Post, [BadPost])
	from_json = |v|
		match v {
			Object(_) => {
				id = J.str(v, "id")
				if id == "" {
					Err(BadPost)
				} else {
					Ok({
						id,
						channel_id: J.str(v, "channel_id"),
						user_id: J.str(v, "user_id"),
						message: J.str(v, "message"),
						create_at: J.int(v, "create_at") ?? 0,
						root_id: J.str(v, "root_id"),
						post_type: J.str(v, "type"),
					})
				}
			}
			_ => Err(BadPost)
		}

	parse : Str -> Try(Post, [BadPost])
	parse = |text|
		match J.parse(text) {
			Ok(v) => from_json(v)
			Err(_) => Err(BadPost)
		}

	## `{order: [id…], posts: {id: post}}` → posts in `order` (newest-first
	## from the API). Ids missing from `posts` are dropped, like
	## `.map(id => posts[id]).filter(Boolean)` in the reference.
	from_page : JsonValue -> List(Post)
	from_page = |page| {
		posts_obj = page.get_or_null("posts")
		J.list(page, "order").keep_oks(|id_v|
			match id_v {
				String(id) =>
					match posts_obj.get(id) {
						Ok(p) => from_json(p)
						Err(_) => Err(BadPost)
					}
				_ => Err(BadPost)
			})
	}

	## Test/fixture constructor.
	mk : Str, I64, Str -> Post
	mk = |id, create_at, user_id| {
		id,
		channel_id: "chan1",
		user_id,
		message: "msg ${id}",
		create_at,
		root_id: "",
		post_type: "",
	}

	to_json : Post -> JsonValue
	to_json = |p|
		J.obj([
			("id", J.string(p.id)),
			("channel_id", J.string(p.channel_id)),
			("user_id", J.string(p.user_id)),
			("message", J.string(p.message)),
			("create_at", J.int_value(p.create_at)),
			("root_id", J.string(p.root_id)),
			("type", J.string(p.post_type)),
		])
}

expect {
	p = Post.parse("{\"id\":\"p1\",\"channel_id\":\"c\",\"user_id\":\"u\",\"message\":\"hi\",\"create_at\":1751558400000,\"root_id\":\"\",\"type\":\"system_join_channel\"}")
	match p {
		Ok(post) => post.id == "p1" and post.create_at == 1751558400000 and post.post_type == "system_join_channel"
		Err(_) => Bool.False
	}
}

expect Post.parse("not json") == Err(BadPost)

expect {
	page = J.parse("{\"order\":[\"b\",\"missing\",\"a\"],\"posts\":{\"a\":{\"id\":\"a\",\"create_at\":1},\"b\":{\"id\":\"b\",\"create_at\":2}}}") ?? Null
	Post.from_page(page).map(|p| p.id) == ["b", "a"]
}

expect {
	p = Post.mk("p9", 900, "u")
	Post.from_json(Post.to_json(p)) == Ok(p)
}
