# Port brief: optional Tailscale identity authentication → Roc

You are adding the OPTIONAL Tailscale identity authentication feature to this Roc
port of janus's `mattermost-channel` MCP server. The TypeScript reference has
LOCKED the env contract; you implement as much of it as the Roc platform honestly
allows, and document precisely what it does not.

**Read first (READ-ONLY — never modify):**

1. `/home/nullvariable/projects/janus-public/docs/tailscale-auth.md` — the locked
   contract: env table, unset-vs-empty semantics, unknown-name fail-fast, the
   `ALLOW` OR-grammar, deny-on-WhoIs-failure, per-request reauth.
2. The TS implementation on that branch: `mattermost-channel/tailscale-auth.ts`
   (policy/config), `tailscale-runtime.ts` (child-tailscaled mechanism), tests.
3. This repo's `PORT-NOTES.md` — you documented the platform walls yourself:
   basic-cli has no TCP listen, no concurrency, no unix-socket HTTP; it CAN
   spawn child processes, and its `Http` module has TLS.

## What you build — the honest option space

Implement the **config contract fully, always**: parse and validate every
`MATTERMOST_TSNET_*` variable with the reference's exact semantics — trimmed;
unset vs empty differ (explicitly empty = startup error); unknown names = startup
error; a nonempty TSNET config must enable at least one half; errors never echo
the auth key; the `ALLOW` grammar parses and validates per the contract.

Then assess each half honestly against the platform (re-verify platform
capabilities against the current basic-cli version rather than assuming):

1. **Client auth (`LISTEN`).** Requires an inbound TCP/HTTP listener. If basic-cli
   still cannot listen, then per the contract's fail-fast philosophy you must
   REJECT `MATTERMOST_TSNET_LISTEN` at startup with a clear
   "not supported on this platform" error — never silently ignore it. Document
   the infeasibility in PORT-NOTES and docs.
2. **Service auth (`EXPECT_MM_DEVICE`).** Plausibly implementable via a child
   `tailscaled` (userspace networking, isolated state dir + socket, joined with
   the auth key — same child flags as the TS reference documents) plus a spawned
   `tailscale --socket=<sock> whois --json <mattermost-host-ip>` for the identity
   lookup, then the normal HTTPS connection to Mattermost. Note the trust-model
   difference from the TS reference and the Go port: you verify identity via the
   child node but do NOT route the Mattermost traffic through it — document that
   honestly. If any part proves infeasible on the platform, the
   documented-infeasibility outcome is acceptable SUCCESS: the gap analysis is a
   deliverable, not a failure.

Where a half is implemented, its semantics must match the contract exactly
(EXPECT_MM_DEVICE = exact `Node.Hostinfo.Hostname`, case-insensitive, one
terminal dot ignored; mismatch or WhoIs failure = refuse to connect + log).

## Tests

`roc test src/main.roc` green (existing tests untouched). New tests: the full
config validation table (every fail-fast case, unset-vs-empty, unknown names),
the ALLOW grammar parser, and — for whatever halves you implement — accept/refuse
paths with fakes (a fake `tailscale` CLI binary for whois parsing is the natural
seam). e2e additions optional but welcome.

## Deliverables

- Implementation + tests on `main`, committed as you go. Do NOT push.
- `docs/tailscale-auth.md` in THIS repo: contract summary, what Roc implements,
  what it rejects and why (with the platform evidence), deployment sketch for
  the implemented halves.
- `PORT-NOTES.md` addendum: every new wall this feature hits, with the platform
  evidence (module/function you checked), plus what Roc would need to reach
  full parity (e.g. a TCP listener in basic-cli).
- No real keys, hosts, or tailnet names — `tskey-auth-PLACEHOLDER` fixtures only.
- Secret-scan your own diff (`git diff origin/main`) before declaring done.

The user has explicitly accepted asymmetry across the three languages; your job
is the maximum honest implementation plus a precise record of the boundary.
