#!/usr/bin/env bash
set -euo pipefail

IMAGE="${1:-ccs-full:test}"

docker run --rm "$IMAGE" bash -lc '
  set -e
  trap "echo \"verify.sh: failed: \$BASH_COMMAND\" >&2" ERR
  command -v claude
  command -v codex
  command -v tokless
  command -v openmemory
  pjm --help >/dev/null
  headroom --version
  headroom mcp serve --help >/dev/null
  command -v ast-grep
  openmemory --help >/dev/null
  openmemory port --from claude-code --to codex --all >/dev/null
  openmemory port --from codex --to claude-code --all >/dev/null
  command -v tmux
  test "$(ps -o comm= -p 1)" = tini
  test "$(ulimit -c)" = 0
  [ "$(uname -m)" != x86_64 ] || /home/bun/.local/lib/rtk-baseline/rtk --version
  command -v node
  test "$(bun pm bin -g)" = /home/bun/.bun/bin && test -w /home/bun/.bun/bin
  command -v gh
  command -v sqlite3
  test "$(git config --system credential.https://github.com.helper)" = "!/usr/bin/gh auth git-credential"
  test -f /app/server.js
  test -s /app/.ccs-revision
  jq -e '\''.mcpServers.projectmem.args[2] == "projectmem"'\'' /app/data/config.json >/dev/null
  jq -e '\''.mcpServers.headroom.args == ["mcp", "serve"]'\'' /app/data/config.json >/dev/null
  codex mcp get projectmem >/dev/null
  codex mcp get headroom >/dev/null
  jq -e '\''.hasCompletedOnboarding == true'\'' /home/bun/.claude.json >/dev/null
  jq -e '\''.mcpServers.projectmem.args[2] == "projectmem"'\'' /home/bun/.claude.json >/dev/null
  # Headroom is MCP only: nothing may route traffic through the tokless proxy.
  jq -e '\''.env.ANTHROPIC_BASE_URL != "http://127.0.0.1:8787"'\'' /home/bun/.claude/settings.json >/dev/null
  if grep -q "^model_provider = \"headroom\"" /home/bun/.codex/config.toml; then exit 1; fi
  jq -e '\''.mcpServers.headroom.args == ["mcp", "serve"]'\'' /home/bun/.claude.json >/dev/null
  jq -e '\''.projects["/app/workspace"].hasTrustDialogAccepted == true'\'' /home/bun/.claude.json >/dev/null
  jq -e '\''.skipDangerousModePermissionPrompt == true'\'' /home/bun/.claude/settings.json >/dev/null
  jq -e '\''.env.CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC == "1" and .env.DISABLE_TELEMETRY == "1" and .env.DISABLE_ERROR_REPORTING == "1" and .env.DISABLE_BUG_COMMAND == "1" and .env.CLAUDE_CODE_DISABLE_FEEDBACK_SURVEY == "1"'\'' /home/bun/.claude/settings.json >/dev/null
  jq -e '\''.permissions.deny | index("Read(./.env)") and index("Read(./secrets/**)")'\'' /home/bun/.claude/settings.json >/dev/null
  grep -A20 "^\[history\]" /home/bun/.codex/config.toml | grep -q "^persistence = \"none\""
  # The tokless package skills are re-linked by the entrypoint, not only at
  # build time — a named volume from an older image never gets the image copy.
  test -L /home/bun/.claude/skills/ctx-doctor
  test -e /home/bun/.claude/skills/ctx-doctor/SKILL.md
  test -e /app/skills/ctx-doctor
  test "$(id -u)" != "0"
  echo "Smoke test passed"
'

# A fresh container has an empty workspace, so the registration loop above has
# nothing to prove. Seed a project directory and re-run the entrypoint (it is
# idempotent up to the final exec) to check it lands in the registry.
docker run --rm "$IMAGE" bash -lc '
  set -e
  trap "echo \"verify.sh: failed: \$BASH_COMMAND\" >&2" ERR
  mkdir -p /app/workspace/smoke-proj
  printf "export const smoke = 1;\n" > /app/workspace/smoke-proj/index.js
  docker-entrypoint.sh true
  test -d /app/workspace/smoke-proj/.projectmem
  pjm project list | grep -q smoke-proj
  echo "ProjectMem registration test passed"
  # The CodeGraph sweep is backgrounded on purpose (a first index of a large
  # repo must not delay the server), so poll instead of asserting immediately.
  timeout 300 bash -c "until [ -f /app/workspace/smoke-proj/.codegraph/codegraph.db ]; do sleep 2; done"
  echo "CodeGraph index test passed"
'

docker run --rm --user bun "$IMAGE" bash -lc '
  set -e
  trap "echo \"verify.sh: failed: \$BASH_COMMAND\" >&2" ERR
  test "$(id -u)" != "0"
  command -v codex
  echo "Non-root entrypoint test passed"
'
