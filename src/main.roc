app [main!] {
	pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
	mcp: "https://github.com/Karakatiza666/roc-mcp-sdk/releases/download/0.0.3/EdXXAsG8NbSKd8b92V5wg1MiMZAKBzf98Ua1jzJrwfED.tar.zst",
}

import pf.Stdout
import J
import Post
import Inbound
import Access
import Ws
import Client
import ClientTest
import Typing
import Mcp

main! = |_args| {
	Stdout.line!(J.encode(J.obj([("ok", J.bool(Bool.True))])))?
	Ok({})
}
