import mcp.JsonValue

## Optional Tailscale identity authentication: the pure half of
## tailscale-auth.ts. The locked MATTERMOST_TSNET_* contract (config parsing
## and validation), the ALLOW grammar, WhoIs decoding, the allowlist policy
## and the service-side checks. No effects: the child tailscaled, LocalAPI
## and the HTTP listener live in Tailnet.roc and main.roc.
##
## Error messages never include the auth key or any other value.
Tsnet :: [].{
	Config : {
		auth_key : Str,
		listen : [Off, Port(U16)],
		allow : List(Str),
		hostname : Str,
		state_dir : Str,
		expected_device : [Off, Device(Str)],
		control_url : [Default, Url(Str)],
	}

	Identity : { id : Str, device : Str, login : [None, Login(Str)], tags : List(Str) }

	prefix : Str
	prefix = "MATTERMOST_TSNET_"

	names : List(Str)
	names = ["AUTHKEY", "LISTEN", "ALLOW", "HOSTNAME", "STATE_DIR", "EXPECT_MM_DEVICE", "CONTROL_URL"]

	# ---------------------------------------------------------------------
	# Configuration (parseTsnetConfig)
	# ---------------------------------------------------------------------

	## `vars` is every defined variable whose name starts with
	## MATTERMOST_TSNET_ (process env merged over the state-dir .env; process
	## wins). An explicitly empty value is present here and fails; an unset
	## variable is simply absent. No TSNET variables at all -> Disabled.
	parse_config : List((Str, Str)), Str, Str -> Try([Disabled, Enabled(Tsnet.Config)], Str)
	parse_config = |all_vars, mm_state_dir, channel_id| {
		vars = all_vars.keep_if(|(k, _)| k.starts_with(prefix))
		if vars.is_empty() {
			return Ok(Disabled)
		}
		for (key, _) in vars {
			if !names.contains(key.drop_prefix(prefix)) {
				return Err("Unknown MATTERMOST_TSNET_ variable: ${key}")
			}
		}
		for (key, value) in vars {
			if value.trim().is_empty() {
				return Err("${key} must not be empty")
			}
		}
		get = |name|
			match vars.find_first(|(k, _)| k == "${prefix}${name}") {
				Ok((_, value)) => Set(value.trim())
				Err(_) => Unset
			}
		listen_spec = get("LISTEN")
		device_spec = get("EXPECT_MM_DEVICE")
		if listen_spec == Unset and device_spec == Unset {
			return Err("MATTERMOST_TSNET_ configuration requires MATTERMOST_TSNET_LISTEN or MATTERMOST_TSNET_EXPECT_MM_DEVICE")
		}
		auth_key = match get("AUTHKEY") {
			Set(key) if key.starts_with("tskey-") => key
			_ => return Err("MATTERMOST_TSNET_AUTHKEY is required (tskey-...)")
		}
		allow_spec = get("ALLOW")
		(listen, allow) = match listen_spec {
			Set(spec) => {
				port = parse_listen(spec) ? |_| "MATTERMOST_TSNET_LISTEN must be :1 through :65535"
				match allow_spec {
					Set(rules) => (Port(port), parse_allow(rules) ? |_| "Invalid MATTERMOST_TSNET_ALLOW rule")
					Unset => return Err("MATTERMOST_TSNET_ALLOW is required for LISTEN (deny by default)")
				}
			}
			Unset =>
				match allow_spec {
					Set(_) => return Err("MATTERMOST_TSNET_ALLOW requires LISTEN")
					Unset => (Off, [])
				}
		}
		node_name = match get("HOSTNAME") {
			Set(name) => name
			Unset => "mattermost-mcp-${Str.from_utf8_lossy(channel_id.to_utf8().take_first(8))}"
		}
		if !is_valid_host(node_name) or node_name.contains(".") {
			return Err("Invalid MATTERMOST_TSNET_HOSTNAME")
		}
		expected_device = match device_spec {
			Set(device) => {
				if !is_valid_host(normalize_host(device)) {
					return Err("Invalid MATTERMOST_TSNET_EXPECT_MM_DEVICE")
				}
				Device(device)
			}
			Unset => Off
		}
		control_url = match get("CONTROL_URL") {
			Set(url) => {
				if !is_valid_control_url(url) {
					return Err("Invalid MATTERMOST_TSNET_CONTROL_URL")
				}
				Url(url)
			}
			Unset => Default
		}
		state_dir = match get("STATE_DIR") {
			Set(dir) => dir
			Unset => "${trim_trailing_slashes(mm_state_dir)}/tsnet"
		}
		Ok(Enabled({ auth_key, listen, allow, hostname: node_name, state_dir, expected_device, control_url }))
	}

	## `:<decimal port>`, 1-65535. No host binding, no URL.
	parse_listen : Str -> Try(U16, [BadListen])
	parse_listen = |spec| {
		digits = spec.drop_prefix(":")
		if !spec.starts_with(":") or digits.is_empty() or !digits.to_utf8().all(is_digit) {
			return Err(BadListen)
		}
		# overlong digit strings overflow U64 and are out of range anyway
		n = U64.from_str(digits) ? |_| BadListen
		if n < 1 or n > 65535 Err(BadListen) else Ok(n.to_u16_wrap())
	}

	trim_trailing_slashes : Str -> Str
	trim_trailing_slashes = |path|
		if path.ends_with("/") and path != "/" trim_trailing_slashes(path.drop_suffix("/")) else path

	# ---------------------------------------------------------------------
	# Hostnames
	# ---------------------------------------------------------------------

	## `hostname()` in the reference: lower-case, ignore one terminal dot.
	normalize_host : Str -> Str
	normalize_host = |name| name.with_ascii_lowercased().drop_suffix(".")

	## DNS-style name: at most 253 bytes, dot-separated labels of 1-63
	## letters/digits/hyphens that begin and end with a letter or digit.
	is_valid_host : Str -> Bool
	is_valid_host = |name|
		name.to_utf8().len() <= 253 and name.split_on(".").all(is_valid_label)

	is_valid_label : Str -> Bool
	is_valid_label = |label| {
		bytes = label.to_utf8()
		n = bytes.len()
		ends_ok = match (bytes.first(), bytes.last()) {
			(Ok(a), Ok(z)) => is_alnum(a) and is_alnum(z)
			_ => Bool.False
		}
		n >= 1 and n <= 63 and ends_ok and bytes.all(|c| is_alnum(c) or c == '-')
	}

	is_alnum : U8 -> Bool
	is_alnum = |c| (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or is_digit(c)

	is_digit : U8 -> Bool
	is_digit = |c| c >= '0' and c <= '9'

	## http(s) URL with a host, without embedded credentials or a fragment.
	## Hand-rolled (no URL parser): stricter than WHATWG `new URL` in that any
	## `@` in the authority is refused, even an empty userinfo.
	is_valid_control_url : Str -> Bool
	is_valid_control_url = |url| {
		lower = url.with_ascii_lowercased()
		rest =
			if lower.starts_with("http://") {
				url.to_utf8().drop_first(7)
			} else if lower.starts_with("https://") {
				url.to_utf8().drop_first(8)
			} else {
				return Bool.False
			}
		authority = rest.split_first('/').map_ok(|p| p.before) ?? rest
		authority2 = authority.split_first('?').map_ok(|p| p.before) ?? authority
		host_part = authority2.split_first('#').map_ok(|p| p.before) ?? authority2
		fragment_empty = match rest.split_first('#') {
			Ok(parts) => parts.after.is_empty()
			Err(_) => Bool.True
		}
		!host_part.is_empty()
		and !host_part.contains('@')
		and !rest.any(|c| c <= ' ' or c == 127)
		and fragment_empty
	}

	# ---------------------------------------------------------------------
	# ALLOW grammar
	# ---------------------------------------------------------------------

	## Comma-separated OR rules, each trimmed. Empty entries (including a
	## trailing comma) and unknown syntax fail. No implicit allow-all.
	parse_allow : Str -> Try(List(Str), [InvalidRule])
	parse_allow = |spec| {
		rules = spec.split_on(",").map(Str.trim)
		if rules.all(is_valid_rule) Ok(rules) else Err(InvalidRule)
	}

	is_valid_rule : Str -> Bool
	is_valid_rule = |rule|
		if rule == "*" {
			Bool.True
		} else if rule.starts_with("user:") {
			# /^user:[^\s,:]+$/
			login = rule.drop_prefix("user:")
			!login.is_empty() and !login.to_utf8().any(|c| c == ',' or c == ':' or is_ascii_space(c)) and !has_unicode_space(login)
		} else if rule.starts_with("tag:") {
			# /^tag:[a-zA-Z0-9][a-zA-Z0-9-]*$/
			tag = rule.drop_prefix("tag:").to_utf8()
			match tag.first() {
				Ok(c) => is_alnum(c) and tag.all(|b| is_alnum(b) or b == '-')
				Err(_) => Bool.False
			}
		} else if rule.starts_with("device:") {
			is_valid_host(rule.drop_prefix("device:"))
		} else {
			Bool.False
		}

	is_ascii_space : U8 -> Bool
	is_ascii_space = |c| c == ' ' or (c >= 9 and c <= 13)

	## The non-ASCII members of JavaScript's `\s`.
	has_unicode_space : Str -> Bool
	has_unicode_space = |text|
		["\u(a0)", "\u(1680)", "\u(2000)", "\u(2001)", "\u(2002)", "\u(2003)", "\u(2004)", "\u(2005)", "\u(2006)", "\u(2007)", "\u(2008)", "\u(2009)", "\u(200a)", "\u(2028)", "\u(2029)", "\u(202f)", "\u(205f)", "\u(3000)", "\u(feff)"]
			.any(|sp| text.contains(sp))

	# ---------------------------------------------------------------------
	# WhoIs and the allowlist policy
	# ---------------------------------------------------------------------

	## LocalAPI `/localapi/v0/whois?addr=<ip>` for a literal IP only.
	whois_path : Str -> Try(Str, [NotAnIp])
	whois_path = |ip|
		if is_ip(ip) Ok("/localapi/v0/whois?addr=${ip.replace_each(":", "%3A")}") else Err(NotAnIp)

	## A nonempty Node.StableID and Node.Hostinfo.Hostname, and Node.Tags
	## absent or an array of strings. Anything else is unknown/malformed.
	decode_whois : JsonValue -> Try(Tsnet.Identity, [Malformed])
	decode_whois = |raw| {
		node = raw.get("Node") ? |_| Malformed
		id = match node.get("StableID") {
			Ok(String(s)) if !s.is_empty() => s
			_ => return Err(Malformed)
		}
		host = match node.get("Hostinfo") {
			Ok(info) =>
				match info.get("Hostname") {
					Ok(String(s)) if !s.is_empty() => s
					_ => return Err(Malformed)
				}
			Err(_) => return Err(Malformed)
		}
		tags = match node.get("Tags") {
			Err(NotFound) => []
			Ok(Array(items)) => {
				strs = items.keep_oks(|t|
					match t {
						String(s) => Ok(s)
						_ => Err(NotAString)
					})
				if strs.len() != items.len() return Err(Malformed)
				strs
			}
			Ok(_) => return Err(Malformed)
		}
		login = match raw.get("UserProfile") {
			Ok(profile) =>
				match profile.get("LoginName") {
					Ok(String(s)) => Login(s)
					_ => None
				}
			Err(_) => None
		}
		Ok({ id, device: normalize_host(host), login, tags })
	}

	## OR over the rules. User rules match untagged nodes only; tag rules are
	## exact entries; device rules compare the normalized hostname.
	allowed : Tsnet.Identity, List(Str) -> Bool
	allowed = |identity, rules|
		if identity.id.is_empty() or identity.device.is_empty() {
			Bool.False
		} else {
			rules.any(|rule|
				if rule == "*" {
					Bool.True
				} else if rule.starts_with("user:") {
					identity.tags.is_empty() and identity.login == Login(rule.drop_prefix("user:"))
				} else if rule.starts_with("tag:") {
					identity.tags.contains(rule)
				} else if rule.starts_with("device:") {
					identity.device == normalize_host(rule.drop_prefix("device:"))
				} else {
					Bool.False
				})
		}

	## The source address Serve supplies: X-Forwarded-For must be exactly one
	## literal IP. Lists, hostnames and a missing header are refused.
	source_address : List((Str, Str)) -> Try(Str, [MissingOrInvalidSource])
	source_address = |headers| {
		values = headers.keep_if(|(k, _)| k == "x-forwarded-for").map(|(_, v)| v)
		ip = Str.join_with(values, ", ")
		if is_ip(ip) Ok(ip) else Err(MissingOrInvalidSource)
	}

	## Outbound check: exact device hostname (normalized) and, once pinned,
	## the same stable node id.
	verify_service : Tsnet.Identity, Str, [Unpinned, Pinned(Str)] -> Try(Tsnet.Identity, [DeviceMismatch])
	verify_service = |identity, expected, pinned| {
		id_ok = match pinned {
			Unpinned => Bool.True
			Pinned(id) => identity.id == id
		}
		if identity.device == normalize_host(expected) and id_ok Ok(identity) else Err(DeviceMismatch)
	}

	## Resolve the Mattermost host only against the child's authenticated
	## netmap (`/localapi/v0/status` Peer map): exact tailnet IP, full
	## MagicDNS name, or unambiguous short name. Never ambient DNS.
	resolve_peer : JsonValue, Str -> Try(Str, [NoUniquePeer, NoTailnetAddress])
	resolve_peer = |status, host| {
		name = normalize_host(host.drop_prefix("[").drop_suffix("]"))
		peers = match status.get("Peer") {
			Ok(Object(pairs)) => pairs.map(|(_, p)| p)
			_ => []
		}
		ips_of = |p|
			match p.get("TailscaleIPs") {
				Ok(Array(items)) =>
					items.keep_oks(|v|
						match v {
							String(s) => Ok(s)
							_ => Err(NotAString)
						})
				_ => []
			}
		dns_of = |p|
			match p.get("DNSName") {
				Ok(String(s)) => normalize_host(s)
				_ => ""
			}
		matches = peers.keep_if(|p| {
			dns = dns_of(p)
			short = dns.split_first(".").map_ok(|parts| parts.before) ?? dns
			ips_of(p).contains(name) or dns == name or (!name.contains(".") and short == name)
		})
		if matches.len() != 1 {
			return Err(NoUniquePeer)
		}
		if is_ip(name) {
			return Ok(name)
		}
		peer = matches.first() ? |_| NoUniquePeer
		ips_of(peer).find_first(is_ip).map_err(|_| NoTailnetAddress)
	}

	# ---------------------------------------------------------------------
	# Literal IP addresses (node:net isIP, without IPv6 zone ids)
	# ---------------------------------------------------------------------

	is_ip : Str -> Bool
	is_ip = |text| is_ipv4(text) or is_ipv6(text)

	## Dotted quad, each part 0-255 without leading zeros.
	is_ipv4 : Str -> Bool
	is_ipv4 = |text| {
		parts = text.split_on(".")
		parts.len() == 4
		and parts.all(|part| {
			b = part.to_utf8()
			ok_digits = !b.is_empty() and b.len() <= 3 and b.all(is_digit)
			no_lead_zero = b.len() == 1 or b.first() != Ok('0')
			ok_digits and no_lead_zero and (U64.from_str(part) ?? 999) <= 255
		})
	}

	is_ipv6 : Str -> Bool
	is_ipv6 = |text| {
		halves = text.split_on("::")
		if halves.len() > 2 {
			return Bool.False
		}
		compressed = halves.len() == 2
		groups = |half| if half.is_empty() [] else half.split_on(":")
		all_groups = halves.join_map(groups)
		# an embedded IPv4 may only be the very last group
		last_index = if all_groups.is_empty() 0 else all_groups.len() - 1
		valid = all_groups.map_with_index(|g, i| is_hex_group(g) or (i == last_index and !text.ends_with("::") and is_ipv4(g))).all(|ok| ok)
		width = all_groups.fold(0, |acc, g| if is_ipv4(g) acc + 2 else acc + 1)
		if !valid {
			Bool.False
		} else if compressed {
			width <= 7
		} else {
			width == 8
		}
	}

	is_hex_group : Str -> Bool
	is_hex_group = |g| {
		b = g.to_utf8()
		!b.is_empty() and b.len() <= 4 and b.all(|c| is_digit(c) or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F'))
	}
}

# --- config: fixtures (tailscale-auth.test.ts) --------------------------------

base_env : List((Str, Str))
base_env = [
	("MATTERMOST_TSNET_AUTHKEY", "tskey-auth-PLACEHOLDER"),
	("MATTERMOST_TSNET_LISTEN", ":8443"),
	("MATTERMOST_TSNET_ALLOW", "user:agent@example.invalid"),
]

## base_env with one variable replaced (Set) or removed (Unset).
patched : Str, [Set(Str), Unset] -> List((Str, Str))
patched = |name, change| {
	kept = base_env.keep_if(|(k, _)| k != name)
	match change {
		Set(value) => kept.append((name, value))
		Unset => kept
	}
}

cfg_of : List((Str, Str)) -> Try([Disabled, Enabled(Tsnet.Config)], Str)
cfg_of = |vars| Tsnet.parse_config(vars, "/state", "abcdefgh1234")

fails : List((Str, Str)) -> Bool
fails = |vars| cfg_of(vars).is_err()

expect cfg_of([]) == Ok(Disabled)
expect cfg_of([("MATTERMOST_URL", "https://mm.example.invalid")]) == Ok(Disabled)

# locked defaults
expect
	cfg_of(base_env)
	== Ok(Enabled({
		auth_key: "tskey-auth-PLACEHOLDER",
		listen: Port(8443),
		allow: ["user:agent@example.invalid"],
		hostname: "mattermost-mcp-abcdefgh",
		state_dir: "/state/tsnet",
		expected_device: Off,
		control_url: Default,
	}))

# independent halves: service-only has no listener
expect
	match cfg_of([("MATTERMOST_TSNET_AUTHKEY", "tskey-auth-PLACEHOLDER"), ("MATTERMOST_TSNET_EXPECT_MM_DEVICE", "mm-device")]) {
		Ok(Enabled(c)) => c.listen == Off and c.expected_device == Device("mm-device") and c.allow == []
		_ => Bool.False
	}

# all overrides, values trimmed
expect
	match cfg_of(base_env.concat([("MATTERMOST_TSNET_EXPECT_MM_DEVICE", " mm-device "), ("MATTERMOST_TSNET_STATE_DIR", " /custom "), ("MATTERMOST_TSNET_HOSTNAME", "bridge"), ("MATTERMOST_TSNET_CONTROL_URL", "http://127.0.0.1:8080")])) {
		Ok(Enabled(c)) => c.state_dir == "/custom" and c.hostname == "bridge" and c.expected_device == Device("mm-device") and c.control_url == Url("http://127.0.0.1:8080")
		_ => Bool.False
	}

expect Tsnet.parse_config(base_env, "/state/", "abcdefgh").map_ok(|r| match r { Enabled(c) => c.state_dir Disabled => "" }) == Ok("/state/tsnet")

# --- config: every fail-fast case -------------------------------------------

expect fails(patched("MATTERMOST_TSNET_ALLOW", Unset)) # missing allow with LISTEN
expect fails(patched("MATTERMOST_TSNET_ALLOW", Set(" "))) # whitespace-only = empty
expect fails(patched("MATTERMOST_TSNET_ALLOW", Set(""))) # explicitly empty
expect fails(patched("MATTERMOST_TSNET_AUTHKEY", Unset)) # missing key
expect fails(patched("MATTERMOST_TSNET_AUTHKEY", Set("invalid"))) # not tskey-
expect fails(patched("MATTERMOST_TSNET_LISTEN", Set(":0")))
expect fails(patched("MATTERMOST_TSNET_LISTEN", Set(":65536")))
expect fails(patched("MATTERMOST_TSNET_LISTEN", Set(":99999999999999999999999")))
expect fails(patched("MATTERMOST_TSNET_LISTEN", Set("0.0.0.0:8443"))) # host binding
expect fails(patched("MATTERMOST_TSNET_LISTEN", Set("8443")))
expect fails(patched("MATTERMOST_TSNET_LISTEN", Set(":")))
expect fails(patched("MATTERMOST_TSNET_LISTEN", Set(":84a3")))
expect fails(patched("MATTERMOST_TSNET_LISTEN", Set("https://x:8443")))
expect fails(base_env.append(("MATTERMOST_TSNET_TYPO", "yes"))) # unknown name
expect fails(base_env.append(("MATTERMOST_TSNET_listen", ":8443"))) # names are case-sensitive
expect fails(patched("MATTERMOST_TSNET_ALLOW", Set("email:agent"))) # invalid rule
expect fails(patched("MATTERMOST_TSNET_HOSTNAME", Set("../bridge")))
expect fails(patched("MATTERMOST_TSNET_HOSTNAME", Set("bridge.example"))) # no dots in node names
expect fails(patched("MATTERMOST_TSNET_HOSTNAME", Set("-bridge")))
expect fails(patched("MATTERMOST_TSNET_CONTROL_URL", Set("file:///etc/hosts")))
expect fails(patched("MATTERMOST_TSNET_CONTROL_URL", Set("https://user:pw@control.example.invalid")))
expect fails(patched("MATTERMOST_TSNET_CONTROL_URL", Set("https://control.example.invalid/#frag")))
expect fails(patched("MATTERMOST_TSNET_CONTROL_URL", Set("https://")))
expect fails(patched("MATTERMOST_TSNET_CONTROL_URL", Set("not a url")))
expect fails(patched("MATTERMOST_TSNET_EXPECT_MM_DEVICE", Set("mm_device")))
expect fails(patched("MATTERMOST_TSNET_EXPECT_MM_DEVICE", Set("mm-device:443")))
expect fails(patched("MATTERMOST_TSNET_STATE_DIR", Set(""))) # explicitly empty optional var

expect !fails(patched("MATTERMOST_TSNET_CONTROL_URL", Set("HTTPS://control.example.invalid/path?q=1")))
expect !fails(patched("MATTERMOST_TSNET_EXPECT_MM_DEVICE", Set("MM-Device.")))
expect !fails(patched("MATTERMOST_TSNET_LISTEN", Set(":1")))
expect !fails(patched("MATTERMOST_TSNET_LISTEN", Set(":65535")))

# orphan settings: a nonempty TSNET config must enable a half
expect fails([("MATTERMOST_TSNET_AUTHKEY", "tskey-auth-PLACEHOLDER")])
expect fails([("MATTERMOST_TSNET_STATE_DIR", "/state")])
expect fails([("MATTERMOST_TSNET_AUTHKEY", "tskey-auth-PLACEHOLDER"), ("MATTERMOST_TSNET_EXPECT_MM_DEVICE", "mm-device"), ("MATTERMOST_TSNET_ALLOW", "*")]) # ALLOW without LISTEN

# the default node name comes from the channel id and must itself be valid
expect Tsnet.parse_config(base_env, "/state", "ab_defgh").is_err()

# errors never echo the auth key
expect
	[
		patched("MATTERMOST_TSNET_LISTEN", Set(":0")),
		patched("MATTERMOST_TSNET_ALLOW", Unset),
		patched("MATTERMOST_TSNET_HOSTNAME", Set("../bridge")),
		patched("MATTERMOST_TSNET_AUTHKEY", Set("tskey")),
		[("MATTERMOST_TSNET_AUTHKEY", "tskey-auth-PLACEHOLDER")],
		base_env.append(("MATTERMOST_TSNET_TYPO", "tskey-auth-PLACEHOLDER")),
	].all(|vars|
		match cfg_of(vars) {
			Err(msg) => !msg.contains("PLACEHOLDER") and !msg.contains("tskey-auth")
			Ok(_) => Bool.False
		})

# --- ALLOW grammar ------------------------------------------------------------

fixture_identity : Tsnet.Identity
fixture_identity = { id: "node-fixture", device: "mm-device", login: Login("agent@example.invalid"), tags: [] }

allows : Tsnet.Identity, Str -> Bool
allows = |identity, spec|
	match Tsnet.parse_allow(spec) {
		Ok(rules) => Tsnet.allowed(identity, rules)
		Err(_) => Bool.False
	}

expect ["*", "user:agent@example.invalid", "device:MM-DEVICE"].all(|r| allows(fixture_identity, r))
expect allows({ ..fixture_identity, tags: ["tag:agents"] }, "tag:agents")
expect allows(fixture_identity, " tag:other, device:mm-device ") # trimmed entries, OR
expect ["user:Agent@example.invalid", "user:agent", "device:mm", "tag:agents", "device:mm-device-2"].all(|r| !allows(fixture_identity, r))
expect !Tsnet.allowed(fixture_identity, [])
expect !Tsnet.allowed({ ..fixture_identity, id: "" }, ["*"])
expect !Tsnet.allowed({ ..fixture_identity, device: "" }, ["*"])
# tagged nodes never match user rules
expect !Tsnet.allowed({ ..fixture_identity, tags: ["tag:agents"] }, ["user:agent@example.invalid"])
expect !Tsnet.allowed({ ..fixture_identity, login: None }, ["user:agent@example.invalid"])
expect ["", "user:", "tag:tag:agents", "device:", "*,", "user:agent *", "tag:", "tag:-x", "device:*", "device:mm:443", "device:mm-device.", ",*", "user:a,b:c", "*:", "user:a\u(a0)b"].all(|r| Tsnet.parse_allow(r).is_err())
expect Tsnet.parse_allow("*, user:a@b.invalid ,tag:x-1,device:host.example") == Ok(["*", "user:a@b.invalid", "tag:x-1", "device:host.example"])

# --- WhoIs decoding -----------------------------------------------------------

whois_of : Str -> Try(Tsnet.Identity, [Malformed])
whois_of = |text|
	match JsonValue.parse(text) {
		Ok(v) => Tsnet.decode_whois(v)
		Err(_) => Err(Malformed)
	}

fixture_whois : Str
fixture_whois = "{\"Node\":{\"StableID\":\"node-fixture\",\"Hostinfo\":{\"Hostname\":\"MM-Device\"},\"Tags\":[]},\"UserProfile\":{\"LoginName\":\"agent@example.invalid\"}}"

expect whois_of(fixture_whois) == Ok(fixture_identity)
expect whois_of("{\"Node\":{\"StableID\":\"n\",\"Hostinfo\":{\"Hostname\":\"h\"}}}") == Ok({ id: "n", device: "h", login: None, tags: [] })
expect whois_of("{\"Node\":{\"StableID\":\"n\",\"Hostinfo\":{\"Hostname\":\"h\"},\"Tags\":[\"tag:a\"]}}").map_ok(|i| i.tags) == Ok(["tag:a"])
expect
	[
		"{}",
		"{\"Node\":{}}",
		"{\"Node\":{\"StableID\":\"\",\"Hostinfo\":{\"Hostname\":\"h\"}}}",
		"{\"Node\":{\"StableID\":\"n\",\"Hostinfo\":{\"Hostname\":\"\"}}}",
		"{\"Node\":{\"StableID\":\"n\"}}",
		"{\"Node\":{\"StableID\":7,\"Hostinfo\":{\"Hostname\":\"h\"}}}",
		"{\"Node\":{\"StableID\":\"n\",\"Hostinfo\":{\"Hostname\":\"h\"},\"Tags\":[1]}}",
		"{\"Node\":{\"StableID\":\"n\",\"Hostinfo\":{\"Hostname\":\"h\"},\"Tags\":null}}",
		"{\"Node\":{\"StableID\":\"n\",\"Hostinfo\":{\"Hostname\":\"h\"},\"Tags\":\"tag:a\"}}",
		"not json",
	].all(|t| whois_of(t) == Err(Malformed))

expect Tsnet.whois_path("100.64.0.10") == Ok("/localapi/v0/whois?addr=100.64.0.10")
expect Tsnet.whois_path("fd7a:115c:a1e0::1") == Ok("/localapi/v0/whois?addr=fd7a%3A115c%3Aa1e0%3A%3A1")
expect Tsnet.whois_path("mm-device") == Err(NotAnIp)

# --- literal IPs and the forwarded source address ------------------------------

expect ["100.64.0.10", "0.0.0.0", "255.255.255.255", "fd7a:115c:a1e0::1", "::1", "::", "1:2:3:4:5:6:7:8", "::ffff:100.64.0.1", "1::"].all(Tsnet.is_ip)
expect ["", "256.1.1.1", "01.1.1.1", "1.1.1", "1.1.1.1.1", "mm-device", "1:2:3:4:5:6:7", "1:2:3:4:5:6:7:8:9", "1::2::3", "12345::1", "100.64.0.1, 100.64.0.2", " 100.64.0.1", "fe80::1%eth0", "::1.2.3.4:1"].all(|t| !Tsnet.is_ip(t))

expect Tsnet.source_address([("x-forwarded-for", "100.64.0.10")]) == Ok("100.64.0.10")
expect Tsnet.source_address([]) == Err(MissingOrInvalidSource)
expect Tsnet.source_address([("x-forwarded-for", "")]) == Err(MissingOrInvalidSource)
expect Tsnet.source_address([("x-forwarded-for", "100.64.0.1, 100.64.0.2")]) == Err(MissingOrInvalidSource)
# two headers combine into a list, as Headers.get does, and are refused
expect Tsnet.source_address([("x-forwarded-for", "100.64.0.1"), ("x-forwarded-for", "100.64.0.2")]) == Err(MissingOrInvalidSource)
expect Tsnet.source_address([("x-forwarded-for", "mm-device")]) == Err(MissingOrInvalidSource)

# --- service checks (implemented, rejected at runtime; see docs) -----------------

expect Tsnet.verify_service(fixture_identity, "MM-DEVICE.", Unpinned) == Ok(fixture_identity)
expect Tsnet.verify_service(fixture_identity, "other", Unpinned) == Err(DeviceMismatch)
expect Tsnet.verify_service(fixture_identity, "mm-device", Pinned("old-node")) == Err(DeviceMismatch)
expect Tsnet.verify_service(fixture_identity, "mm-device", Pinned("node-fixture")) == Ok(fixture_identity)

fixture_status : Str -> JsonValue
fixture_status = |peers| JsonValue.parse("{\"Peer\":{${peers}}}") ?? Null

one_peer : Str
one_peer = "\"one\":{\"DNSName\":\"mm-device.example.invalid.\",\"TailscaleIPs\":[\"100.64.0.10\",\"fd7a:115c:a1e0::a\"]}"

expect ["mm-device", "mm-device.example.invalid", "MM-Device.example.invalid.", "100.64.0.10"].all(|h| Tsnet.resolve_peer(fixture_status(one_peer), h) == Ok("100.64.0.10"))
expect Tsnet.resolve_peer(fixture_status(one_peer), "[fd7a:115c:a1e0::a]") == Ok("fd7a:115c:a1e0::a")
expect Tsnet.resolve_peer(fixture_status(one_peer), "public.example.invalid") == Err(NoUniquePeer)
expect Tsnet.resolve_peer(fixture_status("${one_peer},${one_peer.replace_first("one", "two")}"), "mm-device") == Err(NoUniquePeer)
expect Tsnet.resolve_peer(fixture_status("\"one\":{\"DNSName\":\"mm-device.example.invalid.\",\"TailscaleIPs\":[]}"), "mm-device") == Err(NoTailnetAddress)
