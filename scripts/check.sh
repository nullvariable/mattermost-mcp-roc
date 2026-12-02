#!/usr/bin/env bash
# Pure tests, release build, then the end-to-end suites against the binary.
set -euo pipefail
cd "$(dirname "$0")/.."
roc test src/main.roc
roc build src/main.roc --output=./mattermost-mcp-roc
python3 tests/e2e.py ./mattermost-mcp-roc
python3 tests/e2e_tsnet.py ./mattermost-mcp-roc
