#!/bin/sh
set -eu

# --- Tooling (installed here instead of a Dockerfile; skipped when already present) ---
APT_PKGS=""
for c in bash:bash git:git rg:ripgrep curl:curl python3:python3; do
  command -v "${c%%:*}" >/dev/null 2>&1 || APT_PKGS="$APT_PKGS ${c#*:}"
done
if [ -n "$APT_PKGS" ]; then
  echo "--- Installing:$APT_PKGS ---"
  # shellcheck disable=SC2086
  apt-get update -qq && apt-get install -y --no-install-recommends -qq ca-certificates $APT_PKGS \
    && rm -rf /var/lib/apt/lists/* \
    || echo "WARN: apt install failed (no network?) — continuing"
fi

if ! command -v pi >/dev/null 2>&1; then
  echo "--- Installing pi coding agent ---"
  npm install -g --ignore-scripts @earendil-works/pi-coding-agent
fi

# Understand-Anything: run its installer only if its dashboard skill isn't there yet
if [ -z "$(find /root/.understand-anything /root/.agents -iname SKILL.md -path '*understand-dashboard*' 2>/dev/null | head -n 1)" ]; then
  echo "--- Installing Understand-Anything for pi ---"
  curl -fsSL https://raw.githubusercontent.com/Egonex-AI/Understand-Anything/main/install.sh | bash -s pi \
    || echo "WARN: Understand-Anything install failed — continuing"
fi

# Patch understand-dashboard skills to bind 0.0.0.0 (reached from outside the container)
find /root/.understand-anything /root/.agents -iname "SKILL.md" -path "*understand-dashboard*" 2>/dev/null | while read -r f; do
  sed -i 's/--host 127\.0\.0\.1/--host 0.0.0.0/g' "$f"
done

# Link centrally stored skills (./shared/skills) into pi's skills dir
if [ -d /skills ]; then
  mkdir -p /root/.agents/skills
  for d in /skills/*/; do
    [ -d "$d" ] || continue
    n=$(basename "$d")
    [ -e "/root/.agents/skills/$n" ] || ln -s "$d" "/root/.agents/skills/$n"
  done
fi

ENDPOINT="${ENDPOINT:-"http://llm:8080/v1"}"
CTX_SIZE="${CTX_SIZE:-32768}"
MAX_TOKENS="${MAX_TOKENS:-8192}"
VAULT_ENDPOINT="${VAULT_ENDPOINT:-}"
VAULT_MCP_KEY="${VAULT_MCP_KEY:-}"
VAULT_EXPOSURE="${VAULT_EXPOSURE:-direct}"   # direct | deferred | codemode
PI_THINKING_LEVEL="${PI_THINKING_LEVEL:-high}"   # off | low | high | xhigh (what Qwen4 supports)
SEARXNG_BASE_URL="${SEARXNG_BASE_URL:-http://searxng:8080}"
# Docker's default bridge networks live in 172.16.0.0/12; override if yours differs
SEARXNG_ALLOW_RANGE="${SEARXNG_ALLOW_RANGE:-172.16.0.0/12}"

# Model id/name: strip folders, ".gguf" and split suffix "-00001-of-00002"
MODEL_ID=$(basename "${MODEL_FILE:?MODEL_FILE must be set}" .gguf | sed 's/-[0-9]\{5\}-of-[0-9]\{5\}$//')
MODEL_NAME="${MODEL_ID} (Local)"

# Advertise image input only when a vision projector is configured
if [ -n "${MMPROJ_FILE:-}" ]; then
  MODEL_INPUT='["text", "image"]'
else
  MODEL_INPUT='["text"]'
fi

mkdir -p /root/.pi/agent

# Ensure pi packages are installed (persisted in the pi-agent-home volume)
for pkg in pi-plan pi-web-access; do
  if [ ! -d "/root/.pi/agent/npm/node_modules/$pkg" ]; then
    pi install "npm:$pkg" || echo "WARN: failed to install $pkg — continuing"
  fi
done

# MCP: use pi's built-in MCP support (pi >= 0.99).
# Remove the old pi-mcp-extension if present; it would replace the built-in one.
if [ -d /root/.pi/agent/npm/node_modules/pi-mcp-extension ]; then
  pi remove npm:pi-mcp-extension || echo "WARN: failed to remove pi-mcp-extension — continuing"
fi
# Undo an earlier "-builtin:mcp" in settings.json (leaves other settings alone)
node -e '
const fs = require("fs"), f = "/root/.pi/agent/settings.json";
let s;
try { s = JSON.parse(fs.readFileSync(f, "utf8")); } catch (e) { process.exit(0); }
if (Array.isArray(s.extensions) && s.extensions.includes("-builtin:mcp")) {
  s.extensions = s.extensions.filter(x => x !== "-builtin:mcp");
  fs.writeFileSync(f, JSON.stringify(s, null, 2) + "\n");
}
' || echo "WARN: could not update settings.json — continuing"

# Start the local model at the chosen thinking level (pi's default is "medium")
MODEL_KEY="llama-local/$MODEL_ID" PI_THINKING_LEVEL="$PI_THINKING_LEVEL" node -e '
const fs = require("fs"), f = "/root/.pi/agent/settings.json";
let s = {};
try { s = JSON.parse(fs.readFileSync(f, "utf8")); } catch (e) {}
s.modelThinkingLevels = { ...(s.modelThinkingLevels || {}), [process.env.MODEL_KEY]: process.env.PI_THINKING_LEVEL };
// Also set the global default: Pi'"'"'s default "medium" is hidden for Qwen4, and Pi then falls back to "low"
s.defaultThinkingLevel = process.env.PI_THINKING_LEVEL;
fs.writeFileSync(f, JSON.stringify(s, null, 2) + "\n");
' || echo "WARN: could not set thinking level — continuing"

# Rebuild mcp.json from scratch so old pi-mcp-extension fields don't linger.
# The bearer token stays in the environment (VAULT_MCP_KEY), not in the file.
rm -f /root/.pi/agent/mcp.json
if [ -n "$VAULT_ENDPOINT" ]; then
  pi mcp add vault --url "$VAULT_ENDPOINT" --bearer-token-env-var VAULT_MCP_KEY \
    || echo "WARN: failed to register vault MCP server — continuing"
  # Expose the vault tools directly to the model (default would be codemode-only)
  VAULT_EXPOSURE="$VAULT_EXPOSURE" node -e '
const fs = require("fs"), f = "/root/.pi/agent/mcp.json";
const c = JSON.parse(fs.readFileSync(f, "utf8"));
c.mcpServers.vault.exposure = process.env.VAULT_EXPOSURE;
fs.writeFileSync(f, JSON.stringify(c, null, 2) + "\n");
' || echo "WARN: could not set vault exposure — continuing"
fi

# Web search: SearXNG only (no Exa/other fallbacks); allow Docker's private range
cat > /root/.pi/agent/web-search.json <<EOF
{
  "searxngBaseUrl": "${SEARXNG_BASE_URL}",
  "webSearch": { "allowedProviders": ["searxng"] },
  "ssrf": { "allowRanges": ["${SEARXNG_ALLOW_RANGE}"] }
}
EOF

# models.json for the local llama.cpp model (built with node so empty values stay valid JSON)
#  - thinking level goes to the chat template as reasoning_effort (llama.cpp ignores a
#    top-level reasoning_effort field, so Pi's level never reached the model before)
#  - only the levels Qwen4 knows are offered: off / low / high / xhigh
#  - earlier reasoning is replayed in history, as Qwen4's preserve_thinking expects
#  - "off" switches to Qwen's non-thinking sampling values
ENDPOINT="$ENDPOINT" MODEL_ID="$MODEL_ID" MODEL_NAME="$MODEL_NAME" MODEL_INPUT="$MODEL_INPUT" \
CTX_SIZE="$CTX_SIZE" MAX_TOKENS="$MAX_TOKENS" node -e '
const fs = require("fs"), e = process.env;
const num = (v) => { const n = Number(v); return v === undefined || v === "" || !Number.isFinite(n) ? undefined : n; };
const clean = (o) => Object.fromEntries(Object.entries(o).filter(([, v]) => v !== undefined));
const thinkingSampling = clean({
  temperature: num(e.TEMPERATURE), top_p: num(e.TOP_P), top_k: num(e.TOP_K),
  min_p: num(e.MIN_P), presence_penalty: num(e.PRESENCE_PENALTY),
});
const config = {
  providers: {
    "llama-local": {
      baseUrl: e.ENDPOINT,
      api: "openai-completions",
      apiKey: "dummy",
      compat: {
        supportsDeveloperRole: false,
        supportsReasoningEffort: false,
        maxTokensField: "max_tokens",
        thinkingFormat: "chat-template",
        chatTemplateKwargs: {
          enable_thinking: { "$var": "thinking.enabled" },
          reasoning_effort: { "$var": "thinking.effort" },
          preserve_thinking: true,
        },
        requiresReasoningContentOnAssistantMessages: true,
      },
      models: [{
        id: e.MODEL_ID,
        name: e.MODEL_NAME,
        reasoning: true,
        input: JSON.parse(e.MODEL_INPUT),
        cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
        contextWindow: Number(e.CTX_SIZE),
        maxTokens: Number(e.MAX_TOKENS),
        thinkingLevelMap: { off: "off", minimal: null, low: "low", medium: null, high: "high", xhigh: "xhigh" },
        samplingParams: thinkingSampling,
        samplingParamsByThinkingLevel: {
          off: { temperature: 0.7, top_p: 0.8, top_k: 20, min_p: 0, presence_penalty: 1.5 },
        },
      }],
    },
  },
};
fs.writeFileSync("/root/.pi/agent/models.json", JSON.stringify(config, null, 2) + "\n");
' || echo "WARN: could not write models.json — continuing"

# Update pi itself and all installed packages on every start
pi update --all || pi update --self --extensions || echo "WARN: pi update failed — continuing"
exec tail -f /dev/null