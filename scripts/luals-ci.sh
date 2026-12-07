#!/usr/bin/env bash
#
# The step `luals` of .testing.lua on the hosted ubuntu leg: `testing lint luals --all`, LuaLS at Warning level with
# the library the editor gives it (docs/CI.md, "The luals preset"), held at zero. That leg installs the pinned
# lua-language-server of ci.workflow.luals; there a missing tool is an error.
#
#   scripts/luals-ci.sh    # exit 0: no findings; 1: findings (printed); 77: not in GitHub Actions (skipped)
#
# A local run skips (77): LuaLS indexes the runtime every time (minutes on Windows), too long for the profile the
# pre-push hook and the proofs run. Locally it is `scripts/test.sh ci --profile=strict` or `testing lint luals --all`.

set -euo pipefail
cd "$(dirname "$0")/.."

if [ -z "${GITHUB_ACTIONS:-}" ]; then
  echo "luals-ci: not in GitHub Actions, skipped (locally: scripts/test.sh ci --profile=strict)" >&2
  exit 77
fi
command -v lua-language-server >/dev/null || {
  echo "::error title=luals-ci::lua-language-server is not on PATH of this runner (ci.workflow.luals)"
  exit 1
}
exec nvim -n -i NONE --headless -u NONE -l scripts/testing.lua lint luals --all --no-agent
