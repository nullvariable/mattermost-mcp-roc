# mattermost-mcp-roc

A port of [janus](https://github.com/nullvariable/janus)'s `mattermost-channel` MCP server to [Roc](https://roc-lang.org): one Mattermost channel bridged to an MCP agent runtime over stdio, with the production resilience stack — websocket ping keepalive (half-dead socket detection), exponential reconnect backoff, last-seen persistence with ordered backfill, and cross-process post dedupe.

**Status: in progress.** The port brief lives in [docs/PORTING.md](docs/PORTING.md); the engineering log will land as `PORT-NOTES.md`.

Why port a working server? The TypeScript original accumulated its behaviors from real production failures — dead websockets that never reset, duplicate delivery across processes, posts lost during reconnects. Re-deriving the same guarantees in a new language is both a hardening exercise and a benchmark: what does this kind of infrastructure glue look like in Roc, Go, or TypeScript when each has to earn the same behaviors?

MIT license. See [LICENSE](LICENSE).
