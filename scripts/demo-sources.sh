#!/usr/bin/env bash
# On-cluster email, chat and calendar for the demo-assistant profile
# (demo/README.md). Run as a cluster admin with `oc` logged in.
#
#   scripts/demo-sources.sh install            Mailpit, Mattermost, Radicale in openshell-agents
#   scripts/demo-sources.sh profiles           render their governance profiles into
#                                              overrides/governance-profiles (commit and push)
#   scripts/demo-sources.sh seed <user>        demo data for <user>, and their provider
#                                              credentials in Vault (hub/saw-<user>/...)
#   scripts/demo-sources.sh verify <user>      check the seeded data is intact
#   scripts/demo-sources.sh reset <user>       remove only <user>'s demo data
#   scripts/demo-sources.sh values <user>      print the overrides/saw-users.yaml entry
#   scripts/demo-sources.sh uninstall          remove the three services
#
# DEMO_USERS (default "alice") lists every user who gets a login on Mailpit
# and Radicale; re-run install after changing it. Passwords are generated
# once into the Secret saw-demo-sources-auth and never printed.
set -euo pipefail

NS=${NS:-openshell-agents}
AUTH_SECRET=saw-demo-sources-auth
DEMO_USERS=${DEMO_USERS:-alice}
VAULT_NS=${VAULT_NS:-vault}
VAULT_POD=${VAULT_POD:-vault-0}
KEYS_NS=${KEYS_NS:-imperative}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
STATE_DIR=${STATE_DIR:-$HOME/.config/saw-demo-sources}

die() { echo "demo-sources: $*" >&2; exit 1; }
log() { echo "demo-sources: $*" >&2; }

cluster_domain() {
  local apps
  apps=$(oc get ingresses.config/cluster -o jsonpath='{.spec.domain}')
  [[ "$apps" == apps.* ]] || die "unexpected ingress domain '$apps'"
  echo "${apps#apps.}"
}

secret_value() {  # key -> value ("" when absent)
  oc -n "$NS" get secret "$AUTH_SECRET" -o "jsonpath={.data.$1}" 2>/dev/null | base64 -d 2>/dev/null || true
}

user_password() {  # stable per-user password, created on first use
  local key="user-$1" value
  value=$(secret_value "$key")
  if [[ -z "$value" ]]; then
    value=$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))')
    printf '{"stringData":{"%s":"%s"}}' "$key" "$value" |
      oc -n "$NS" patch secret "$AUTH_SECRET" --type merge --patch-file /dev/stdin >/dev/null
  fi
  printf '%s' "$value"
}

valid_user() {
  [[ "$1" =~ ^[a-z][a-z0-9-]{0,18}$ ]] || die "user must be a lowercase name of at most 19 characters"
}

ensure_auth() {
  if ! oc -n "$NS" get secret "$AUTH_SECRET" >/dev/null 2>&1; then
    oc -n "$NS" create secret generic "$AUTH_SECRET" \
      --from-literal=mattermost-admin-user=saw-demo-admin \
      --from-literal=mattermost-admin-password="$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))')" \
      --from-literal=postgres-password="$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))')" >/dev/null
    log "created Secret $NS/$AUTH_SECRET"
  fi
  local mailpit="" htpasswd="" user password
  for user in $DEMO_USERS; do
    valid_user "$user"
    password=$(user_password "$user")
    mailpit+="${mailpit:+ }$user:$password"
    htpasswd+="$user:$password"$'\n'
  done
  oc -n "$NS" create secret generic "$AUTH_SECRET-render" --dry-run=client -o json \
    --from-literal=mailpit-ui-auth="$mailpit" --from-literal=radicale-htpasswd="$htpasswd" |
    python3 -c 'import json,sys; print(json.dumps({"data": json.load(sys.stdin)["data"]}))' |
    oc -n "$NS" patch secret "$AUTH_SECRET" --type merge --patch-file /dev/stdin >/dev/null
}

cmd_install() {
  command -v helm >/dev/null || die "helm is required"
  local domain; domain=$(cluster_domain)
  oc get namespace "$NS" >/dev/null || die "namespace $NS does not exist; install the pattern first"
  # The Mattermost and Radicale images use fixed UIDs: scope anyuid to one account.
  oc -n "$NS" create serviceaccount saw-demo --dry-run=client -o yaml | oc apply -f - >/dev/null
  oc -n "$NS" create rolebinding saw-demo-anyuid --clusterrole=system:openshift:scc:anyuid \
    --serviceaccount="$NS:saw-demo" --dry-run=client -o yaml | oc apply -f - >/dev/null
  ensure_auth
  local svc host
  for svc in mailpit mattermost radicale; do
    host="$svc-ui-openshell-agents.apps.$domain"
    case "$svc" in
      mattermost) set -- --set-string "postgresCredentials.password=$(secret_value postgres-password)" ;;
      *) set -- --set-string "auth.secretName=$AUTH_SECRET" ;;
    esac
    helm upgrade --install "saw-demo-$svc" "$ROOT/demo/charts/$svc" -n "$NS" \
      --set route.enabled=true --set-string "route.host=$host" "$@" >/dev/null
    log "installed $svc at https://$host"
  done
  # Mailpit and Radicale read their logins only at start.
  oc -n "$NS" rollout restart deployment/mailpit deployment/radicale >/dev/null
  oc -n "$NS" rollout status deployment/mailpit deployment/radicale deployment/mattermost --timeout=10m >&2
}

cmd_profiles() {
  local domain dir="$ROOT/overrides/governance-profiles" name
  domain=$(cluster_domain)
  for name in mailpit mattermost calendar; do
    sed "s/CLUSTER_DOMAIN/$domain/g" "$ROOT/demo/profiles/$name.yaml" > "$dir/$name.yaml"
    grep -q "^      - $name.yaml$" "$dir/kustomization.yaml" ||
      sed -i.bak "/^      - custom-inference.yaml$/a\\
      - $name.yaml" "$dir/kustomization.yaml"
  done
  rm -f "$dir/kustomization.yaml.bak"
  log "wrote mailpit, mattermost and calendar profiles for $domain to overrides/governance-profiles."
  log "Commit and push them; Argo CD syncs governance-extra-profiles."
}

forward() {  # start port-forwards; their PIDs go to FORWARDS
  FORWARDS=()
  oc -n "$NS" port-forward svc/mailpit 18025:8025 >/dev/null 2>&1 & FORWARDS+=($!)
  oc -n "$NS" port-forward svc/mattermost 18065:8065 >/dev/null 2>&1 & FORWARDS+=($!)
  oc -n "$NS" port-forward svc/radicale 15232:5232 >/dev/null 2>&1 & FORWARDS+=($!)
  trap 'kill "${FORWARDS[@]}" 2>/dev/null || true' EXIT
  local port
  for port in 18025 18065 15232; do
    for _ in $(seq 1 30); do
      curl -s -o /dev/null "http://127.0.0.1:$port/" && continue 2
      sleep 1
    done
    die "port-forward to 127.0.0.1:$port did not come up"
  done
}

vault_put() {  # path json  (the root token and values travel on stdin only)
  local root_token
  root_token=$(oc get secret vaultkeys -n "$KEYS_NS" -o jsonpath='{.data.vault_data_json}' | base64 -d |
    python3 -c 'import json,sys; print(json.load(sys.stdin)["root_token"])')
  { printf 'export VAULT_TOKEN=%q\n' "$root_token"
    printf 'cat > /tmp/saw-demo.json <<'\''JSON'\''\n%s\nJSON\n' "$2"
    printf 'vault kv put -mount=secret %q @/tmp/saw-demo.json >/dev/null; status=$?; rm -f /tmp/saw-demo.json; exit $status\n' "$1"
  } | oc exec -i -n "$VAULT_NS" "$VAULT_POD" -- sh -s
}

vault_has() {
  local root_token
  root_token=$(oc get secret vaultkeys -n "$KEYS_NS" -o jsonpath='{.data.vault_data_json}' | base64 -d |
    python3 -c 'import json,sys; print(json.load(sys.stdin)["root_token"])')
  printf 'export VAULT_TOKEN=%q\nvault kv get -mount=secret -format=json %q\n' "$root_token" "$1" |
    oc exec -i -n "$VAULT_NS" "$VAULT_POD" -- sh -s 2>/dev/null
}

cmd_data() {  # action user
  local action=$1 user=${2:-}
  [[ -n "$user" ]] || die "usage: $0 $action <user>"
  valid_user "$user"
  [[ " $DEMO_USERS " == *" $user "* ]] || die "$user is not in DEMO_USERS ($DEMO_USERS); add it and re-run install"
  forward
  local out
  out=$(DEMO_USER_PASSWORD=$(user_password "$user") \
        MATTERMOST_ADMIN_USER=$(secret_value mattermost-admin-user) \
        MATTERMOST_ADMIN_PASSWORD=$(secret_value mattermost-admin-password) \
        python3 "$ROOT/demo/seed/demo-sources.py" --action "$action" --user "$user" \
          --cluster-domain "$(cluster_domain)" --state-dir "$STATE_DIR")
  [[ "$action" == seed ]] || return 0
  local name
  for name in mailpit mattermost calendar; do
    vault_put "hub/saw-$user/$name" "$(python3 -c 'import json,sys; print(json.dumps(json.loads(sys.argv[1])[sys.argv[2]]))' "$out" "$name")"
    log "stored $name credential for $user in Vault (secret/hub/saw-$user/$name)"
  done
  # The workspace reads everything under its own prefix; reuse the shared
  # model settings unless the user already has their own.
  if ! vault_has "hub/saw-$user/inference" >/dev/null; then
    local shared
    shared=$(vault_has hub/inference | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["data"]["data"]))') ||
      die "no secret/hub/inference to copy; store hub/saw-$user/inference (api_key, url, model, provider) yourself"
    vault_put "hub/saw-$user/inference" "$shared"
    log "copied secret/hub/inference to secret/hub/saw-$user/inference"
  fi
}

cmd_values() {
  local user=${1:?usage: $0 values <user>} domain
  valid_user "$user"
  domain=$(cluster_domain)
  cat <<YAML
# overrides/saw-users.yaml (users:) -- a VM workspace with the demo assistant
  - name: $user
    profiles: [demo-assistant]
    vaultPrefix: secret/data/hub/saw-$user
    values:
      egress:
        extraAllow:
          - mailpit-ui-openshell-agents.apps.$domain
          - mattermost-ui-openshell-agents.apps.$domain
          - radicale-ui-openshell-agents.apps.$domain
          # and the host of your custom-inference URL
YAML
}

cmd_uninstall() {
  local svc
  for svc in mailpit mattermost radicale; do
    helm uninstall "saw-demo-$svc" -n "$NS" 2>/dev/null || true
  done
  log "removed the services; Secret $AUTH_SECRET and Vault entries are kept"
}

case "${1:-}" in
  install) cmd_install ;;
  profiles) cmd_profiles ;;
  seed|verify|reset) cmd_data "$1" "${2:-}" ;;
  values) cmd_values "${2:-}" ;;
  uninstall) cmd_uninstall ;;
  *) sed -n '2,18p' "$0" >&2; exit 2 ;;
esac
