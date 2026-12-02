You are implementing the Roc port of janus's mattermost-channel MCP server, in this repo (/home/nullvariable/projects/mattermost-mcp-roc). Your full brief is docs/PORTING.md — read it completely before writing any code, then read the reference TypeScript implementation under /home/nullvariable/projects/janus-public/mattermost-channel/ (READ-ONLY: never modify anything outside this repo).

The MCP contract, the 14 required behaviors, the env-var surface, the test requirements, and the required deliverables (README.md, PORT-NOTES.md, passing tests) are all specified in the brief. Follow it.

Ground rules:
- Work only in this repo. ~/projects/janus-public and everything else is read-only.
- No real tokens, URLs, or hosts anywhere — placeholder examples only.
- Commit as you go, with meaningful messages, directly on main.
- Run roc build and roc test yourself and report real output, not intentions.
- When the Roc ecosystem lacks something the brief needs, make the smallest honest choice (hand-roll, scope out, or stub) and document it in PORT-NOTES.md. The gaps are part of the deliverable.
- Roc 0.1.0 is installed at ~/toolchains/roc with the binary on PATH as `roc`.

Plan first, then build, then test, then write the docs, then commit. Finish with a printed summary: test results, what passed, what's stubbed, what's missing, honest gaps.
