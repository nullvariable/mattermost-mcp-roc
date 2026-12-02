import J

## Sender gating (access.ts). `access.json` in the state dir holds
## `{allowFrom: [userId…], policy: "open"|"allowlist"}`; a missing or corrupt
## file means open. Only the read side is ported: the reference's
## addUser/removeUser/setPolicy writers were never called by the server.
Access := { allow_from : List(Str), policy : [Open, Allowlist] }.{
	open : Access
	open = { allow_from: [], policy: Open }

	parse : Str -> Access
	parse = |text|
		match J.parse(text) {
			Ok(v) =>
				match v {
					Object(_) => {
						allow_from = J.list(v, "allowFrom").keep_oks(|id|
							match id {
								String(s) => Ok(s)
								_ => Err(NotAString)
							})
						policy = if J.str(v, "policy") == "allowlist" Allowlist else Open
						{ allow_from, policy }
					}
					_ => open
				}
			Err(_) => open
		}

	is_allowed : Access, Str -> Bool
	is_allowed = |access, user_id|
		match access.policy {
			Open => Bool.True
			Allowlist => access.allow_from.contains(user_id)
		}
}

expect Access.parse("").is_allowed("anyone")
expect Access.parse("{not json").is_allowed("anyone")
expect Access.parse("{\"allowFrom\":[],\"policy\":\"open\"}").is_allowed("anyone")
expect {
	a = Access.parse("{\"allowFrom\":[\"u1\"],\"policy\":\"allowlist\"}")
	a.is_allowed("u1") and !a.is_allowed("u2")
}
expect !Access.parse("{\"policy\":\"allowlist\"}").is_allowed("u1")
expect Access.parse("{\"allowFrom\":[\"u1\"],\"policy\":\"weird\"}").is_allowed("u2")
