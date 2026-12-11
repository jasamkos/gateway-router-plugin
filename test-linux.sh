#!/usr/bin/env bash
# Runs the core suite in a Linux container, as a non-root user: the suite uses POSIX /tmp paths
# Node on Windows cannot open, and its permission-failure cases do nothing under root.
set -euo pipefail
root="$(cd "$(dirname "$0")" && pwd)"
MSYS_NO_PATHCONV=1 docker run --rm -v "$root:/src:ro" node:22-bookworm bash -c '
  apt-get -qq update >/dev/null && apt-get -qq install -y perl shellcheck >/dev/null 2>&1
  cp -r /src /home/node/repo && chown -R node:node /home/node/repo
  su node -c "cd /home/node/repo && git config --global user.email t@t && git config --global user.name t && bash claude-plugin/gateway-router/test.sh && bash claude-plugin/gateway-router/test-limit.sh"'
