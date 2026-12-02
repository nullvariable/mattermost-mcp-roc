## Hand-rolled RFC 6455 client pieces (no websocket package exists for
## basic-cli): URL mapping, the HTTP Upgrade request, masked client frames, and
## an incremental decoder that turns raw TCP bytes into messages.
##
## Pure: the socket I/O lives in main.roc.
Ws :: [].{
	# ---------------------------------------------------------------------
	# URL: MATTERMOST_URL (http/https) -> host, port, websocket path
	# ---------------------------------------------------------------------

	## `url.replace(/^http/, 'ws') + '/api/v4/websocket'`, split into the
	## pieces a raw TCP connect needs. wss:// has no TLS client to run on.
	endpoint : Str -> Try({ host : Str, port : U16, path : Str }, [TlsUnsupported, BadUrl(Str)])
	endpoint = |base_url| {
		url = trim_trailing_slashes(base_url)
		if url.starts_with("https://") or url.starts_with("wss://") {
			return Err(TlsUnsupported)
		}
		rest =
			if url.starts_with("http://") {
				url.drop_prefix("http://")
			} else if url.starts_with("ws://") {
				url.drop_prefix("ws://")
			} else {
				return Err(BadUrl(base_url))
			}
		(authority, prefix) =
			match rest.split_first("/") {
				Ok({ before, after }) => (before, "/${after}")
				Err(_) => (rest, "")
			}
		(host, port) =
			match authority.split_last(":") {
				Ok({ before, after }) =>
					match U16.from_str(after) {
						Ok(p) => (before, p)
						Err(_) => return Err(BadUrl(base_url))
					}
				Err(_) => (authority, 80)
			}
		if host.is_empty() {
			Err(BadUrl(base_url))
		} else {
			Ok({ host, port, path: "${prefix}/api/v4/websocket" })
		}
	}

	trim_trailing_slashes : Str -> Str
	trim_trailing_slashes = |url|
		if url.ends_with("/") trim_trailing_slashes(url.drop_suffix("/")) else url

	# ---------------------------------------------------------------------
	# Handshake
	# ---------------------------------------------------------------------

	## The Upgrade request. No Authorization header: the token goes in the
	## `authentication_challenge` frame after the upgrade, as with the
	## reference's `new WebSocket` client (which cannot set headers).
	handshake_request : { host : Str, port : U16, path : Str }, List(U8) -> Str
	handshake_request = |ep, key_bytes| {
		host_header = if ep.port == 80 ep.host else "${ep.host}:${ep.port.to_str()}"
		key = base64(key_bytes)
		"GET ${ep.path} HTTP/1.1\r\nHost: ${host_header}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: ${key}\r\nSec-WebSocket-Version: 13\r\n\r\n"
	}

	## Status line of the Upgrade response. Sec-WebSocket-Accept is not
	## verified: that needs SHA-1, which neither the builtins nor basic-cli
	## provide (see PORT-NOTES.md).
	is_upgrade_ok : Str -> Bool
	is_upgrade_ok = |status_line| status_line.starts_with("HTTP/1.1 101")

	base64 : List(U8) -> Str
	base64 = |bytes| {
		alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".to_utf8()
		sym = |i| alphabet.get(i.to_u64()) ?? '='
		out = bytes.chunks_of(3).fold(
			[],
			|acc, chunk| {
				b0 = chunk.get(0) ?? 0
				b1 = chunk.get(1) ?? 0
				b2 = chunk.get(2) ?? 0
				c0 = b0.shr_zf_wrap(2)
				c1 = b0.bitwise_and(0x03).shl_wrap(4).bitwise_or(b1.shr_zf_wrap(4))
				c2 = b1.bitwise_and(0x0F).shl_wrap(2).bitwise_or(b2.shr_zf_wrap(6))
				c3 = b2.bitwise_and(0x3F)
				match chunk.len() {
					1 => acc.concat([sym(c0), sym(c1), '=', '='])
					2 => acc.concat([sym(c0), sym(c1), sym(c2), '='])
					_ => acc.concat([sym(c0), sym(c1), sym(c2), sym(c3)])
				}
			},
		)
		Str.from_utf8_lossy(out)
	}

	# ---------------------------------------------------------------------
	# Frames
	# ---------------------------------------------------------------------

	op_text : U8
	op_text = 0x1

	op_close : U8
	op_close = 0x8

	op_ping : U8
	op_ping = 0x9

	op_pong : U8
	op_pong = 0xA

	## One FIN frame from the client. Client frames MUST be masked.
	encode_frame : U8, List(U8), List(U8) -> List(U8)
	encode_frame = |opcode, payload, mask| {
		len = payload.len()
		head = [0x80.U8.bitwise_or(opcode)]
		len_bytes =
			if len < 126 {
				[0x80.U8.bitwise_or(len.to_u8_wrap())]
			} else if len < 65_536 {
				[0x80.U8.bitwise_or(126), (len // 256).to_u8_wrap(), (len % 256).to_u8_wrap()]
			} else {
				[0x80.U8.bitwise_or(127)].concat(be_bytes(len, 8))
			}
		masked = payload.map_with_index(|b, i| b.bitwise_xor(mask.get(i % 4) ?? 0))
		head.concat(len_bytes).concat(mask).concat(masked)
	}

	be_bytes : U64, U64 -> List(U8)
	be_bytes = |value, count| {
		var $out = []
		var $v = value
		var $i = 0
		while $i < count {
			$out = $out.prepend(($v % 256).to_u8_wrap())
			$v = $v // 256
			$i = $i + 1
		}
		$out
	}

	be_value : List(U8) -> U64
	be_value = |bytes| bytes.fold(0, |acc, b| acc * 256 + b.to_u64())

	## Decode one frame from the front of `buf`, or report that more bytes
	## are needed. Server frames are normally unmasked; a masked one is
	## unmasked anyway.
	decode_frame : List(U8) -> Try({ fin : Bool, opcode : U8, payload : List(U8), rest : List(U8) }, [NeedMore])
	decode_frame = |buf| {
		b0 = buf.get(0) ? |_| NeedMore
		b1 = buf.get(1) ? |_| NeedMore
		fin = b0.bitwise_and(0x80) != 0
		opcode = b0.bitwise_and(0x0F)
		masked = b1.bitwise_and(0x80) != 0
		len7 = b1.bitwise_and(0x7F).to_u64()
		(len, header) =
			if len7 == 126 {
				if buf.len() < 4 return Err(NeedMore)
				(be_value(buf.sublist({ start: 2, len: 2 })), 4)
			} else if len7 == 127 {
				if buf.len() < 10 return Err(NeedMore)
				(be_value(buf.sublist({ start: 2, len: 8 })), 10)
			} else {
				(len7, 2)
			}
		mask_len = if masked 4 else 0
		total = header + mask_len + len
		if buf.len() < total {
			Err(NeedMore)
		} else {
			mask = buf.sublist({ start: header, len: mask_len })
			raw = buf.sublist({ start: header + mask_len, len })
			payload = if masked raw.map_with_index(|b, i| b.bitwise_xor(mask.get(i % 4) ?? 0)) else raw
			Ok({ fin, opcode, payload, rest: buf.drop_first(total) })
		}
	}

	# ---------------------------------------------------------------------
	# Message assembly
	# ---------------------------------------------------------------------

	## Unparsed bytes plus any fragmented message in progress.
	new_reader : { buf : List(U8), frag : List(U8), frag_op : U8 }
	new_reader = { buf: [], frag: [], frag_op: 0 }

	## Feed received bytes; get back complete messages. Every decoded frame,
	## including control frames, is reported so the keepalive can treat it
	## as proof of life.
	feed : { buf : List(U8), frag : List(U8), frag_op : U8 }, List(U8) -> ({ buf : List(U8), frag : List(U8), frag_op : U8 }, List([Text(Str), Binary, Ping(List(U8)), Pong, Close]))
	feed = |reader, bytes| {
		var $r = { ..reader, buf: reader.buf.concat(bytes) }
		var $out = []
		var $go = Bool.True
		while $go {
			match decode_frame($r.buf) {
				Err(NeedMore) => {
					$go = Bool.False
				}
				Ok(f) => {
					$r = { ..$r, buf: f.rest }
					if f.opcode == op_ping {
						$out = $out.append(Ping(f.payload))
					} else if f.opcode == op_pong {
						$out = $out.append(Pong)
					} else if f.opcode == op_close {
						$out = $out.append(Close)
					} else {
						# data frame: 0 = continuation, 1 = text, 2 = binary
						op = if f.opcode == 0 $r.frag_op else f.opcode
						data = if f.opcode == 0 $r.frag.concat(f.payload) else f.payload
						if f.fin {
							$r = { ..$r, frag: [], frag_op: 0 }
							$out = $out.append(if op == op_text Text(Str.from_utf8_lossy(data)) else Binary)
						} else {
							$r = { ..$r, frag: data, frag_op: op }
						}
					}
				}
			}
		}
		($r, $out)
	}

	# ---------------------------------------------------------------------
	# Mask keys: xorshift64 (masking is a proxy-cache defence, not crypto)
	# ---------------------------------------------------------------------

	next_rand : U64 -> U64
	next_rand = |seed| {
		x0 = if seed == 0 0x9E3779B97F4A7C15.U64 else seed
		x1 = x0.bitwise_xor(x0.shl_wrap(13))
		x2 = x1.bitwise_xor(x1.shr_zf_wrap(7))
		x2.bitwise_xor(x2.shl_wrap(17))
	}

	rand_bytes : U64, U64 -> (List(U8), U64)
	rand_bytes = |seed, count| {
		var $s = seed
		var $out = []
		while $out.len() < count {
			$s = next_rand($s)
			$out = $out.append(($s % 256).to_u8_wrap())
		}
		($out, $s)
	}
}

expect Ws.endpoint("http://localhost:8065") == Ok({ host: "localhost", port: 8065, path: "/api/v4/websocket" })
expect Ws.endpoint("http://mm.example.com/") == Ok({ host: "mm.example.com", port: 80, path: "/api/v4/websocket" })
expect Ws.endpoint("http://mm.example.com:8080/sub//") == Ok({ host: "mm.example.com", port: 8080, path: "/sub/api/v4/websocket" })
expect Ws.endpoint("https://mm.example.com") == Err(TlsUnsupported)
expect Ws.endpoint("ftp://x") == Err(BadUrl("ftp://x"))

expect Ws.base64("".to_utf8()) == ""
expect Ws.base64("f".to_utf8()) == "Zg=="
expect Ws.base64("fo".to_utf8()) == "Zm8="
expect Ws.base64("foobar".to_utf8()) == "Zm9vYmFy"
expect Ws.base64([0x00, 0xFF, 0x10, 0x80]) == "AP8QgA=="

expect {
	# Example from RFC 6455 §5.7: masked "Hello"
	frame = Ws.encode_frame(Ws.op_text, "Hello".to_utf8(), [0x37, 0xfa, 0x21, 0x3d])
	frame == [0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58]
}

expect {
	# masked frames decode back to the payload; 126-length form round trips
	payload = List.repeat('x', 300)
	frame = Ws.encode_frame(Ws.op_text, payload, [1, 2, 3, 4])
	match Ws.decode_frame(frame.concat([0x89])) {
		Ok(f) => f.payload == payload and f.fin and f.opcode == 1 and f.rest == [0x89]
		Err(_) => Bool.False
	}
}

expect {
	big = List.repeat('y', 70_000)
	match Ws.decode_frame(Ws.encode_frame(Ws.op_text, big, [9, 8, 7, 6])) {
		Ok(f) => f.payload.len() == 70_000
		Err(_) => Bool.False
	}
}

expect Ws.decode_frame([0x81]) == Err(NeedMore)
expect Ws.decode_frame([0x81, 0x05, 'H', 'e']) == Err(NeedMore)

expect {
	# RFC 6455 §5.7: unmasked "Hello" split across two reads, then a ping,
	# then a fragmented text message ("Hel" + "lo").
	(r1, out1) = Ws.feed(Ws.new_reader, [0x81, 0x05, 'H', 'e'])
	(r2, out2) = Ws.feed(r1, ['l', 'l', 'o', 0x89, 0x00])
	(_, out3) = Ws.feed(r2, [0x01, 0x03, 'H', 'e', 'l', 0x80, 0x02, 'l', 'o', 0x88, 0x00])
	out1 == [] and out2 == [Text("Hello"), Ping([])] and out3 == [Text("Hello"), Close]
}

expect {
	(a, s1) = Ws.rand_bytes(42, 4)
	(b, _) = Ws.rand_bytes(s1, 4)
	a.len() == 4 and a != b
}
