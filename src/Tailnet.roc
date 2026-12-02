import pf.Cmd
import pf.Env
import pf.File
import pf.OsStr
import pf.Path
import pf.Sleep
import pf.UnixSocket
import pf.Duration
import mcp.JsonValue
import Tsnet
import Remote

## The child `tailscaled` (startNode in tailscale-runtime.ts): an isolated
## userspace-networking node with its own state dir and LocalAPI socket,
## joined with the auth key. WhoIs goes straight to LocalAPI over the Unix
## socket; lifecycle and Serve use the matching `tailscale` CLI.
##
## Daemon and CLI output is discarded so credentials, login URLs and
## topology never reach the logs; failures get sanitized messages.
Tailnet :: [].{
	Node : { child : Cmd.Child, socket : Str, state_dir : Str, lock : Str, env : List((Str, Str)) }

	cli_timeout_s : U64
	cli_timeout_s = 35

	localapi_timeout_ms : U64
	localapi_timeout_ms = 5_000

	## GET a LocalAPI path and parse the JSON body. Non-2xx is an error.
	local_api! : Str, Str => Try(JsonValue, Str)
	local_api! = |socket, path| {
		limits = { connect_timeout: Duration.millis(localapi_timeout_ms), io_timeout: Duration.millis(localapi_timeout_ms) }
		conn = UnixSocket.connect!(Path.utf8(socket), limits) ? |_| "Tailscale LocalAPI unreachable"
		conn.write_bytes!(Remote.localapi_request(path).to_utf8()) ? |_| "Tailscale LocalAPI write failed"
		var $raw = []
		var $reading = Bool.True
		while $reading {
			match conn.read_up_to!(65_536) {
				Ok(chunk) => {
					$raw = $raw.concat(chunk)
					if $raw.len() > 16_777_216 {
						return Err("Tailscale LocalAPI response too large")
					}
				}
				Err(EndOfInput) => {
					$reading = Bool.False
				}
				Err(_) => return Err("Tailscale LocalAPI read failed or timed out")
			}
		}
		res = Remote.parse_response($raw) ? |_| "Tailscale LocalAPI returned a malformed response"
		if res.status < 200 or res.status >= 300 {
			return Err("Tailscale LocalAPI failed (${res.status.to_str()})")
		}
		JsonValue.parse(Str.from_utf8_lossy(res.body)).map_err(|_| "Tailscale LocalAPI returned invalid JSON")
	}

	## WhoIs for a literal IP through this node's own LocalAPI.
	whois! : Str, Str => Try(Tsnet.Identity, Str)
	whois! = |socket, ip| {
		path = Tsnet.whois_path(ip) ? |_| "WhoIs requires a literal IP"
		raw = local_api!(socket, path)?
		Tsnet.decode_whois(raw).map_err(|_| "WhoIs returned an unknown or malformed identity")
	}

	## Create/lock the state dir, start the child, wait for LocalAPI, clear
	## saved Serve config, then join. Any failure tears everything down.
	start! : Tsnet.Config => Try(Tailnet.Node, Str)
	start! = |cfg| {
		Path.create_all!(Path.utf8(cfg.state_dir)) ? |_| "cannot create MATTERMOST_TSNET_STATE_DIR"
		state_dir = Path.canonicalize!(Path.utf8(cfg.state_dir)).map_ok(Path.display) ? |_| "cannot resolve MATTERMOST_TSNET_STATE_DIR"
		# Path.set_permissions! only accepts regular files, so the directory
		# is made private with chmod(1).
		_ = Cmd.new("chmod").args(["700", OsStr.from_str(state_dir)]).stdout(Null).stderr(Null).call!() ? |_| "cannot make MATTERMOST_TSNET_STATE_DIR private (chmod 700)"
		lock = "${state_dir}/owner.lock"
		# refuse shared state, including stale locks
		Path.create_dir!(Path.utf8(lock)) ? |_| "MATTERMOST_TSNET_STATE_DIR is in use (${lock} exists); one process per state directory"
		path_env = Env.var_str!("PATH") ?? "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
		env = [("PATH", path_env), ("HOME", state_dir), ("XDG_CACHE_HOME", state_dir)]
		socket = "${state_dir}/tailscaled.sock"
		spawned = Cmd.new("tailscaled")
			.args(
				[
					"--tun=userspace-networking",
					"--state=${state_dir}/tailscaled.state",
					"--statedir=${state_dir}",
					"--socket=${socket}",
					"--port=0",
					"--no-logs-no-support",
				].map(OsStr.from_str),
			)
			.clear_envs()
			.envs(env.map(|(k, v)| (OsStr.from_str(k), OsStr.from_str(v))))
			.stdin(Null)
			.stdout(Null)
			.stderr(Null)
			.spawn!()
		child = match spawned {
			Ok(c) => c
			Err(_) => {
				_ = Path.delete_all!(Path.utf8(lock))
				return Err("cannot start tailscaled (is it on PATH?)")
			}
		}
		node = { child, socket, state_dir, lock, env }
		match boot!(node, cfg) {
			Ok({}) => Ok(node)
			Err(msg) => {
				close!(node)
				Err(msg)
			}
		}
	}

	boot! : Tailnet.Node, Tsnet.Config => Try({}, Str)
	boot! = |node, cfg| {
		var $ready = Bool.False
		var $tries = 0
		while !$ready and $tries < 100 {
			if !alive!(node) {
				return Err("Child tailscaled exited during startup")
			}
			match local_api!(node.socket, "/localapi/v0/status") {
				Ok(_) => {
					$ready = Bool.True
				}
				Err(_) => {
					_ = Sleep.millis!(100)
					$tries = $tries + 1
				}
			}
		}
		if !$ready {
			return Err("Child tailscaled LocalAPI did not become ready")
		}
		# Clear persisted Serve/Funnel routes before `up` or exposing anything.
		# tailscale 1.104.5 refuses `serve reset` on a node that has never
		# joined ("netMap is nil"); that is accepted only when LocalAPI shows
		# there is no saved Serve config to clear. Otherwise fail closed.
		match cli!(node, ["serve", "reset"]) {
			Ok({}) => {}
			Err(msg) =>
				match local_api!(node.socket, "/localapi/v0/serve-config") {
					Ok(Null) => {}
					Ok(Object([])) => {}
					_ => return Err(msg)
				}
		}
		key_dir = Env.create_temp_dir_in!(Path.utf8(node.state_dir), "join-") ? |_| "cannot create a private key directory"
		joined = join!(node, cfg, key_dir)
		_ = Path.delete_all!(key_dir)
		joined
	}

	## The key goes in a 0600 file inside a private directory, never argv.
	join! : Tailnet.Node, Tsnet.Config, Path.Path => Try({}, Str)
	join! = |node, cfg, key_dir| {
		key_file = key_dir.join("authkey")
		writer = File.open_writer!(key_file, RequireNew, { create_permissions: OwnerOnly }) ? |_| "cannot write the auth key file"
		writer.write_bytes!(cfg.auth_key.to_utf8()) ? |_| "cannot write the auth key file"
		writer.flush!() ? |_| "cannot write the auth key file"
		login = match cfg.control_url {
			Url(url) => ["--login-server=${url}"]
			Default => []
		}
		cli!(node, ["up", "--auth-key=file:${key_file.display()}", "--hostname=${cfg.hostname}", "--accept-dns=false", "--timeout=30s"].concat(login))
	}

	## `tailscale --socket=<sock> <args>`, output discarded, killed after 35s.
	cli! : Tailnet.Node, List(Str) => Try({}, Str)
	cli! = |node, args| {
		out = Cmd.new("tailscale")
			.args(["--socket=${node.socket}"].concat(args).map(OsStr.from_str))
			.clear_envs()
			.envs(node.env.map(|(k, v)| (OsStr.from_str(k), OsStr.from_str(v))))
			.stdin(Null)
			.stdout(Null)
			.stderr(Null)
			.timeout(Duration.seconds(cli_timeout_s))
			.run!()
		match out {
			Ok(o) if o.status == Exited(0) => Ok({})
			_ => Err("Tailscale command failed; check key, ACLs, HTTPS availability and binary version")
		}
	}

	## Expose the loopback backend on the node's HTTPS port. No Funnel.
	serve! : Tailnet.Node, U16, U16 => Try({}, Str)
	serve! = |node, https_port, backend_port|
		cli!(node, ["serve", "--bg", "--https=${https_port.to_str()}", "http://127.0.0.1:${backend_port.to_str()}"])

	alive! : Tailnet.Node => Bool
	alive! = |node|
		match node.child.poll!() {
			Ok(Running) => Bool.True
			_ => Bool.False
		}

	## SIGTERM (Child.kill! is SIGKILL, so kill(1) sends TERM), a 3 s grace
	## period, then SIGKILL; release the lock either way.
	close! : Tailnet.Node => {}
	close! = |node| {
		if alive!(node) {
			_ = Cmd.new("kill").args(["-TERM", OsStr.from_str(node.child.pid().to_str())]).stdout(Null).stderr(Null).run!()
			var $waited = 0
			while alive!(node) and $waited < 30 {
				_ = Sleep.millis!(100)
				$waited = $waited + 1
			}
		}
		_ = node.child.close!()
		_ = Path.delete_all!(Path.utf8(node.lock))
		{}
	}
}
