#!/usr/bin/env bash
# Point the OpenShell CLI on this machine at a container workspace's gateway.
#
# Container gateways have no Route by default (docs/container-workspaces.md),
# so this goes through `oc port-forward`. The gateway's certificate names
# <user>-gateway.saw-<user>.svc, so that name must resolve to 127.0.0.1:
#
#   echo "127.0.0.1 bob-gateway.saw-bob.svc" | sudo tee -a /etc/hosts
#
# Usage (from the repository root, KUBECONFIG set):
#   demo/devx-demo-sandbox/connect-gateway.sh bob     # configure the CLI once
#   oc port-forward -n saw-bob svc/bob-gateway 17670:17670   # keep running
#   openshell gateway login                           # sign in as bob
#   openshell sandbox list
set -euo pipefail

user="${1:-bob}"
port="${PORT:-17670}"
ns="saw-${user}"
host="${user}-gateway.${ns}.svc"
script_dir="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "${script_dir}/../.." && pwd)"

command -v openshell >/dev/null || { echo "Error: the openshell CLI is required." >&2; exit 1; }
if ! grep -Eq "^[[:space:]]*127\.0\.0\.1[[:space:]].*\b${host//./\\.}\b" /etc/hosts; then
  echo "Error: ${host} must resolve to 127.0.0.1. Add it once:" >&2
  echo "  echo \"127.0.0.1 ${host}\" | sudo tee -a /etc/hosts" >&2
  exit 1
fi

# The gateway CA is published next to the user's reconciler (saw-ctl-<registration>).
ctl="$(oc get configmap -A --field-selector "metadata.name=${user}-gateway-ca" \
  -o jsonpath='{.items[0].metadata.namespace}')"
[[ -n "${ctl}" ]] || { echo "Error: no ${user}-gateway-ca ConfigMap; is the workspace enrolled?" >&2; exit 1; }
ca_dir="${HOME}/.config/openshell/gateways/${user}/mtls"
mkdir -p "${ca_dir}"
oc get configmap "${user}-gateway-ca" -n "${ctl}" -o jsonpath='{.data.ca\.crt}' > "${ca_dir}/ca.crt.tmp"
[[ -s "${ca_dir}/ca.crt.tmp" ]] || { echo "Error: the gateway CA is empty." >&2; exit 1; }
mv "${ca_dir}/ca.crt.tmp" "${ca_dir}/ca.crt"

issuer="https://$("${root}/scripts/keycloak-host.sh" "${KEYCLOAK_NS:-saw-keycloak}")/realms/${KEYCLOAK_REALM:-openshell}"

openshell gateway remove "${user}" >/dev/null 2>&1 || true
openshell gateway add "https://${host}:${port}" --name "${user}" \
  --oidc-issuer "${issuer}" --oidc-client-id "${OIDC_CLIENT_ID:-openshell-cli}"
openshell gateway select "${user}"

cat <<EOF
Gateway ${user} configured at https://${host}:${port}.
Next, in another terminal (keep it running):
  oc port-forward -n ${ns} svc/${user}-gateway ${port}:17670
Then sign in as ${user} and check the sandbox:
  openshell gateway login
  openshell sandbox list
EOF
