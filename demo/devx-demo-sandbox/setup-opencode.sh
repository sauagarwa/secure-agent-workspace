#!/usr/bin/env bash
# Prepare the opencode sandbox of the SAW demo-developer profile.
# Run INSIDE the sandbox, once, after the workspace is up:
#
#   openshell sandbox exec -n coder -- env INFERENCE_URL=... INFERENCE_MODEL=... \
#     bash -s < demo/devx-demo-sandbox/setup-opencode.sh
#
# Inputs (environment, all optional except where noted):
#   INFERENCE_URL   OpenAI-compatible base URL ending in /v1 (required)
#   INFERENCE_MODEL model id served there (required)
#   DEVX_REPO       owner/repo (default sauagarwa/devx-demo)
#
# Credentials are NOT inputs. The sandbox only holds OpenShell placeholders in
# GH_TOKEN and CUSTOM_INFERENCE_API_KEY; the gateway (or the SAW credential
# proxy) swaps in the real value on the wire, for the profile's hosts only.
set -euo pipefail

: "${INFERENCE_URL:?set INFERENCE_URL to the OpenAI-compatible base URL (…/v1)}"
: "${INFERENCE_MODEL:?set INFERENCE_MODEL to the model id}"
DEVX_REPO=${DEVX_REPO:-sauagarwa/devx-demo}
# The retained workspace volume (container workspaces mount it here).
WORKDIR=${WORKDIR:-/sandbox/workspace/devx-demo}

for tool in opencode gh git python3; do
  command -v "$tool" >/dev/null || { echo "missing $tool in the sandbox image" >&2; exit 1; }
done
[[ -n "${GH_TOKEN:-${GITHUB_TOKEN:-}}" ]] || { echo "GH_TOKEN is not set: is the devx-demo-github provider attached?" >&2; exit 1; }

# 1. opencode: one OpenAI-compatible provider, the SAW-governed endpoint.
#    {env:...} is resolved by opencode at request time, so the placeholder
#    (not a real key) is what leaves the process.
mkdir -p "$HOME/.config/opencode"
python3 - "$INFERENCE_URL" "$INFERENCE_MODEL" > "$HOME/.config/opencode/opencode.json" <<'PY'
import json, sys
url, model = sys.argv[1], sys.argv[2]
print(json.dumps({
    "$schema": "https://opencode.ai/config.json",
    "autoupdate": False,
    "share": "disabled",
    "model": f"saw/{model}",
    "provider": {
        "saw": {
            "npm": "@ai-sdk/openai-compatible",
            "name": "SAW inference",
            "options": {"baseURL": url, "apiKey": "{env:CUSTOM_INFERENCE_API_KEY}"},
            "models": {model: {"name": model}},
        }
    },
}, indent=2))
PY

# 2. git: identity, and auth as a header that carries the placeholder. The
#    supervisor substitutes it only on requests to the allowed repository.
git config --global user.name "devx-agent (SAW sandbox)"
git config --global user.email "devx-agent@users.noreply.github.com"
git config --global init.defaultBranch main
git config --global "http.https://github.com/.extraheader" \
  "Authorization: Bearer ${GH_TOKEN:-$GITHUB_TOKEN}"

# 3. The repository.
if [[ ! -d "$WORKDIR/.git" ]]; then
  git clone "https://github.com/$DEVX_REPO.git" "$WORKDIR"
fi
git -C "$WORKDIR" fetch origin
echo
echo "Ready. Start the agent with:  cd $WORKDIR && opencode"
