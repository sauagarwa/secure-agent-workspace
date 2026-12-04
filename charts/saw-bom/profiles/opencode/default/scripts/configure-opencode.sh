#!/bin/sh
# Point opencode at the workspace's inference endpoint (SAW_INFERENCE_*).
# Runs as the sandbox user before the sandbox is ready; the key itself is
# never written: opencode reads it from the placeholder variable.
set -eu
: "${SAW_INFERENCE_BASE_URL:?no inference endpoint}"
: "${SAW_INFERENCE_MODEL:?no inference model}"
: "${SAW_INFERENCE_KEY_ENV:?no inference key variable}"
mkdir -p "$HOME/.config/opencode"
node - "$HOME/.config/opencode/opencode.json" <<'JS'
const fs = require("fs");
const e = process.env;
const model = e.SAW_INFERENCE_MODEL;
const config = {
  $schema: "https://opencode.ai/config.json",
  autoupdate: false,
  share: "disabled",
  model: `saw/${model}`,
  provider: {
    saw: {
      npm: "@ai-sdk/openai-compatible",
      name: "SAW inference",
      options: {baseURL: e.SAW_INFERENCE_BASE_URL, apiKey: `{env:${e.SAW_INFERENCE_KEY_ENV}}`},
      models: {[model]: {name: model}},
    },
  },
};
fs.writeFileSync(process.argv[2], JSON.stringify(config, null, 2) + "\n");
JS
echo "opencode: saw/$SAW_INFERENCE_MODEL at $SAW_INFERENCE_BASE_URL"

# git for sauagarwa/devx-demo: an identity, and auth as a header carrying the
# GH_TOKEN placeholder. The supervisor swaps in the real token only on
# requests to that repository (provider devx-demo-github).
token=${GH_TOKEN:-${GITHUB_TOKEN:-}}
if [ -n "$token" ] && command -v git >/dev/null; then
  git config --global user.name "bob's coding agent (SAW)"
  git config --global user.email "devx-agent@users.noreply.github.com"
  git config --global init.defaultBranch main
  git config --global "http.https://github.com/.extraheader" "Authorization: Bearer $token"
  echo "git: GitHub auth via the devx-demo-github placeholder"
fi
