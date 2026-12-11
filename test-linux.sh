#!/usr/bin/env bash
# Runs every suite in a Linux container, as a non-root user: the core suites use POSIX /tmp paths that Node on
# Windows cannot open, their permission-failure cases do nothing under root, and the mod's engine tests expect
# POSIX paths. Needs Docker. Usage: bash test-linux.sh [--no-mod]   (--no-mod skips installing Claude Code)
set -euo pipefail
root="$(cd "$(dirname "$0")" && pwd)"
mod=1
[ "${1:-}" = "--no-mod" ] && mod=0
MSYS_NO_PATHCONV=1 docker run --rm -e MOD="$mod" -v "$root:/src:ro" node:22-bookworm bash -c '
  set -e
  apt-get -qq update >/dev/null && apt-get -qq install -y perl shellcheck >/dev/null 2>&1
  [ "$MOD" = 1 ] && npm install -g --silent @anthropic-ai/claude-code >/dev/null 2>&1
  cp -r /src /home/node/repo && chown -R node:node /home/node/repo
  su node -s /bin/bash -c "set -eo pipefail; cd /home/node/repo && git config --global user.email t@t && git config --global user.name t
    bash claude-plugin/gateway-router/test.sh
    bash claude-plugin/gateway-router/test-limit.sh
    node --test claude-plugin/gateway-router-mode/hooks/contract.check.mjs 2>&1 | grep -E \"^# (pass|fail)\"
    if [ \"$MOD\" = 1 ]; then claude plugin test claude-plugin/gateway-router-mode 2>&1 | tail -3; fi"'
