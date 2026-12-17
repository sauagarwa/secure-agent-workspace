#!/usr/bin/env bash
# Qualify an OpenShell gateway build for OpenClaw Enterprise (OCE) managed mode.
#
# Installs one throwaway gateway with the settings OCE needs, then drives the
# gateway RPCs OCE's OpenShell drivers use and records PASS/FAIL per check in a
# markdown report. See docs/oce/gateway-qualification.md for what each check
# covers and why.
#
# Needs: oc (or kubectl), helm, grpcurl, jq, git, openssl. Run it against a
# disposable namespace on a test cluster; it creates and deletes a workspace,
# a sandbox and a provider.
#
# Usage (defaults test the build pinned in overrides/values-oce.yaml):
#   RUNTIME_CLASS=kata STORAGE_CLASS=<rwo class> scripts/oce/qualify-gateway.sh
#
# Another build: set OPENSHELL_REF (git tag for chart + protos) and
# GATEWAY_IMAGE / SUPERVISOR_IMAGE / SANDBOX_RUNTIME_IMAGE (repo@sha256 refs).
# Vault: also set VAULT_ADDR, VAULT_ROLE, and optionally VAULT_MOUNT (KV v2
# mount, default secret), VAULT_AUTH_MOUNT (default kubernetes) and
# VAULT_CA_CONFIGMAP (ConfigMap in NAMESPACE with the CA under ca.crt).
#
# DRY_RUN=1 prints every gRPC request instead of sending it and skips the
# cluster entirely (used by tests/scripts to validate the request bodies).

set -uo pipefail

# ---- inputs ------------------------------------------------------------------

OPENSHELL_REPO=${OPENSHELL_REPO:-https://github.com/opendatahub-io/openshell.git}
# Defaults come from the pins in overrides/values-oce.yaml (flat keys under
# global.oce, so a sed lookup is enough).
PINS=${PINS:-$(cd "$(dirname "$0")/../.." && pwd)/overrides/values-oce.yaml}
pin() { sed -n "s/^ *$1: *//p" "$PINS" 2>/dev/null | head -1; }

OPENSHELL_REF=${OPENSHELL_REF:-$(pin openshellRef)}
NAMESPACE=${NAMESPACE:-oce-gateway-qual}
RELEASE=${RELEASE:-openshell-gateway}
WORKSPACE=${WORKSPACE:-ocequal}
SANDBOX=${SANDBOX:-ocequal-sbx}
PROVIDER=${PROVIDER:-ocequal-nvidia}
PROFILE=${PROFILE:-ocequal-inference}
STORAGE_CLASS=${STORAGE_CLASS:-}
WORKSPACE_STORAGE_CLASS=${WORKSPACE_STORAGE_CLASS:-$STORAGE_CLASS}
RUNTIME_CLASS=${RUNTIME_CLASS:-}       # e.g. kata; empty = cluster default
SANDBOX_UID=${SANDBOX_UID:-}           # empty = OpenShift SCC range
LOCAL_PORT=${LOCAL_PORT:-18080}
KEEP=${KEEP:-0}                        # 1 = leave everything installed
DRY_RUN=${DRY_RUN:-0}
WAIT_SECS=${WAIT_SECS:-300}

# Override all three images together when testing another build.
GATEWAY_IMAGE=${GATEWAY_IMAGE:-$(pin openshellGatewayImage)}
SUPERVISOR_IMAGE=${SUPERVISOR_IMAGE:-$(pin openshellSupervisorImage)}
SANDBOX_RUNTIME_IMAGE=${SANDBOX_RUNTIME_IMAGE:-$(pin openshellSandboxImage)}
# The workload the test sandbox runs. The base sandbox image is enough.
TEST_IMAGE=${TEST_IMAGE:-$SANDBOX_RUNTIME_IMAGE}

# Optional: OpenShell's own Vault credential driver.
VAULT_ADDR=${VAULT_ADDR:-}
VAULT_ROLE=${VAULT_ROLE:-}
VAULT_MOUNT=${VAULT_MOUNT:-secret}
VAULT_AUTH_MOUNT=${VAULT_AUTH_MOUNT:-kubernetes}
VAULT_CA_CONFIGMAP=${VAULT_CA_CONFIGMAP:-}
# To confirm G11 the script lists the KV mount itself. The gateway never
# returns credential handles over its API, so this is the only way to see
# them. VAULT_VERIFY_ADDR must be reachable from where the script runs (e.g.
# the Vault Route); the token only needs "list" on <mount>/metadata/openshell/*.
VAULT_VERIFY_ADDR=${VAULT_VERIFY_ADDR:-}
VAULT_VERIFY_TOKEN_FILE=${VAULT_VERIFY_TOKEN_FILE:-}

KUBECTL=${KUBECTL:-$(command -v oc || command -v kubectl || echo kubectl)}
WORKDIR=${WORKDIR:-$(mktemp -d)}
REPORT=${REPORT:-$PWD/oce-gateway-qualification-${OPENSHELL_REF}-$(date +%Y%m%d-%H%M).md}

# ---- small helpers -----------------------------------------------------------

results=()
failures=0

log() { echo "[qualify] $*" >&2; }

record() { # record <id> <PASS|FAIL|SKIP> <what> [detail]
    local detail=${4:-}
    # A failure without its own detail gets the gateway's last error message.
    if [ "$2" = FAIL ] && [ -z "$detail" ] && [ -s "$WORKDIR/last-error" ]; then
        detail=$(sed -n 's/^ *Message: //p' "$WORKDIR/last-error" | head -1)
    fi
    results+=("| $1 | $2 | $3 | ${detail//|/\\|} |")
    [ "$2" = FAIL ] && failures=$((failures + 1))
    log "$1 $2 - $3 ${detail:+($detail)}"
}

need() {
    for tool in "$@"; do
        command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
    done
}

rid() { # a fresh request ID; the gateway only accepts hyphenated UUIDs
    cat /proc/sys/kernel/random/uuid 2>/dev/null \
        || uuidgen 2>/dev/null | tr '[:upper:]' '[:lower:]' \
        || python3 -c 'import uuid; print(uuid.uuid4())'
}

# call <Service/Method> <json>  -> prints the response JSON, non-zero on error
call() {
    local method=$1 body=$2
    # Bodies say request_id: "x" for readability; swap in a real UUID.
    body=$(jq -c --arg id "$(rid)" 'if has("request_id") then .request_id = $id else . end' <<<"$body")
    if [ "$DRY_RUN" = 1 ]; then
        # stderr, because most callers throw stdout away
        printf 'RPC\t%s\t%s\n' "$method" "$(jq -c . <<<"$body")" >&2
        echo '{}'
        return 0
    fi
    : >"$WORKDIR/last-error"
    grpcurl -max-time 60 \
        -import-path "$WORKDIR/openshell/proto" -proto openshell.proto \
        -cacert "$WORKDIR/tls/ca.crt" -cert "$WORKDIR/tls/tls.crt" -key "$WORKDIR/tls/tls.key" \
        -servername "$RELEASE.$NAMESPACE.svc" \
        -d "$body" "127.0.0.1:$LOCAL_PORT" "openshell.v1.$method" 2>"$WORKDIR/last-error"
    local rc=$?
    if [ $rc -ne 0 ]; then
        { echo "== $method"; cat "$WORKDIR/last-error"; } >>"$WORKDIR/grpc-errors.log"
    fi
    return $rc
}

ws() { printf '{"workspace": "%s"}' "$WORKSPACE"; }

vault_keys() { # number of provider credentials OpenShell keeps in Vault
    local out
    out=$(curl -sS -m 20 -X LIST -H "X-Vault-Token: $(cat "$VAULT_VERIFY_TOKEN_FILE")" \
        "$VAULT_VERIFY_ADDR/v1/$VAULT_MOUNT/metadata/openshell/provider-credentials/") || return 1
    # Vault answers 404 with {"errors":[]} when the folder is empty.
    jq -r '(.data.keys // []) | length' <<<"$out"
}

sandbox_field() { # sandbox_field <jq filter> -> value from GetSandbox
    call OpenShell/GetSandbox "{\"workspace_scope\": $(ws), \"name\": \"$SANDBOX\"}" | jq -r "$1"
}

wait_phase() { # wait_phase <PHASE> -> 0 when the sandbox reaches it
    [ "$DRY_RUN" = 1 ] && return 0
    local want=$1 phase deadline=$((SECONDS + WAIT_SECS))
    while [ $SECONDS -lt $deadline ]; do
        phase=$(sandbox_field '.sandbox.status.phase // ""' 2>/dev/null)
        [ "$phase" = "SANDBOX_PHASE_$want" ] && return 0
        [ "$phase" = SANDBOX_PHASE_ERROR ] && return 1
        sleep 5
    done
    return 1
}

managed_ns="openshell-$RELEASE-$WORKSPACE"

# ---- 0. preflight ------------------------------------------------------------

if [ "$DRY_RUN" != 1 ]; then
    need helm grpcurl jq git openssl "$KUBECTL"
    [ -n "$OPENSHELL_REF" ] || { echo "no OPENSHELL_REF (is $PINS there?)" >&2; exit 2; }
    for v in GATEWAY_IMAGE SUPERVISOR_IMAGE SANDBOX_RUNTIME_IMAGE; do
        [[ ${!v} == *@sha256:* ]] || { echo "$v must be a repo@sha256 reference" >&2; exit 2; }
    done
else
    need jq
fi

cleanup() {
    [ "$DRY_RUN" = 1 ] && return
    [ -n "${pf_pid:-}" ] && kill "$pf_pid" 2>/dev/null
    if [ "$KEEP" != 1 ]; then
        log "cleaning up (KEEP=1 to keep)"
        helm uninstall "$RELEASE" -n "$NAMESPACE" --wait >/dev/null 2>&1
        "$KUBECTL" delete namespace "$NAMESPACE" "$managed_ns" --ignore-not-found --wait=false >/dev/null 2>&1
    fi
    rm -rf "$WORKDIR"
}
trap cleanup EXIT

# ---- 1. install the gateway the way OCE configures it ------------------------

image_values() { # image_values <prefix> <repo@sha256:digest>
    local ref=$2 registry rest repo digest
    registry=${ref%%/*}; rest=${ref#*/}
    repo=${rest%@*}; digest=${rest#*@}
    printf '  image:\n    registry: "%s"\n    repository: "%s"\n    digest: "%s"\n    pullPolicy: IfNotPresent\n' \
        "$registry" "$repo" "$digest" | sed "1s/^/$1:\n/"
}

if [ "$DRY_RUN" != 1 ]; then
    log "fetching chart and protos from $OPENSHELL_REPO@$OPENSHELL_REF"
    git clone -q --depth 1 --branch "$OPENSHELL_REF" "$OPENSHELL_REPO" "$WORKDIR/openshell" \
        || { echo "could not clone $OPENSHELL_REF" >&2; exit 2; }

    # The chart refuses to install without the Agent Sandbox API.
    if ! "$KUBECTL" api-resources --api-group=agents.x-k8s.io -o name 2>/dev/null | grep -q '^sandboxes\.'; then
        echo "Agent Sandbox CRDs (agents.x-k8s.io) are not served; install Agent Sandbox first" >&2
        exit 2
    fi
    if [ -n "$RUNTIME_CLASS" ]; then
        attachable=$("$KUBECTL" get runtimeclass "$RUNTIME_CLASS" -o json 2>/dev/null \
            | jq -r '.metadata.labels["openshell.ai/sandbox-attachable"] // "missing"') \
            || { echo "RuntimeClass $RUNTIME_CLASS not found (install charts/oce-kata; see scripts/oce/check-kata.sh)" >&2; exit 2; }
        if [ "$attachable" != true ]; then
            echo "RuntimeClass $RUNTIME_CLASS lacks label openshell.ai/sandbox-attachable=true; OpenShell refuses it" >&2
            exit 2
        fi
    fi

    openshift=0
    if "$KUBECTL" api-resources --api-group=route.openshift.io -o name 2>/dev/null | grep -q '^routes\.'; then
        openshift=1
        log "OpenShift detected: leaving UIDs to the restricted-v2 SCC"
    fi

    "$KUBECTL" create namespace "$NAMESPACE" --dry-run=client -o yaml | "$KUBECTL" apply -f - >/dev/null

    # Mirrors OCE's docs/snippets/openshell-quickstart/kubernetes/openshell-values.jq
    # plus the Kata and Vault settings SAW needs.
    {
        echo "fullnameOverride: $RELEASE"
        echo "serviceAccount: {name: $RELEASE}"
        echo "sandboxServiceAccount: {name: openshell-sandbox}"
        echo "workspaceResources: {enabled: false}"
        if [ "$openshift" = 1 ]; then
            # Same as the chart's ci/values-openshift-scc.yaml: no fixed UID or
            # fsGroup, so restricted-v2 assigns the namespace's range.
            echo "podSecurityContext: {fsGroup: null, seccompProfile: {type: RuntimeDefault}}"
            echo "securityContext:"
            echo "  runAsNonRoot: true"
            echo "  runAsUser: null"
            echo "  allowPrivilegeEscalation: false"
            echo "  capabilities: {drop: [ALL]}"
            echo "supervisor:"
            echo "  podSecurityContext: {runAsUser: null, runAsGroup: null, fsGroup: null}"
        else
            echo "podSecurityContext: {seccompProfile: {type: RuntimeDefault}}"
        fi
        image_values gateway "$GATEWAY_IMAGE"
        image_values supervisor "$SUPERVISOR_IMAGE"
        image_values sandboxRuntime "$SANDBOX_RUNTIME_IMAGE"
        echo "pkiInitJob:"
        echo "  enabled: true"
        echo "  serverDnsNames: [\"$RELEASE.$NAMESPACE.svc\", \"$RELEASE.$NAMESPACE.svc.cluster.local\"]"
        echo "server:"
        echo "  disableTls: false"
        echo "  auth: {allowUnauthenticatedUsers: false}"
        echo "  tls: {enableMtls: true, certSecretName: openshell-server-tls, clientTlsSecretName: openshell-client-tls}"
        echo "  sandboxJwt: {signingSecretName: openshell-jwt-signing-key, gatewayId: $RELEASE}"
        echo "  extraEnv: [{name: OPENSHELL_ENABLE_SANDBOX_UPDATES, value: \"true\"}]"
        [ -n "$SANDBOX_UID" ] && echo "  sandboxUid: $SANDBOX_UID" && echo "  sandboxGid: $SANDBOX_UID"
        [ -n "$STORAGE_CLASS" ] && echo "  dataStorageClass: $STORAGE_CLASS"
        [ -n "$WORKSPACE_STORAGE_CLASS" ] && echo "  workspaceStorageClass: $WORKSPACE_STORAGE_CLASS"
        [ -n "$RUNTIME_CLASS" ] && echo "  defaultRuntimeClassName: $RUNTIME_CLASS"
        echo "  drivers:"
        echo "    kubernetes:"
        echo "      allowDriverConfig: false"
        echo "      resourceAdmission: {enabled: false}"
        echo "      workspaceMode: managed"
        if [ -n "$VAULT_ADDR" ]; then
            echo "  credentialDrivers:"
            echo "    vault:"
            echo "      enabled: true"
            echo "      address: \"$VAULT_ADDR\""
            echo "      mount: \"$VAULT_MOUNT\""
            echo "      kvVersion: \"2\""
            echo "      authMethod: kubernetes"
            echo "      role: \"$VAULT_ROLE\""
            echo "      kubernetesAuthMount: \"$VAULT_AUTH_MOUNT\""
            [ -n "$VAULT_CA_CONFIGMAP" ] && echo "      caConfigMapName: \"$VAULT_CA_CONFIGMAP\""
        fi
        echo "gatewayConfig:"
        echo "  openshell.gateway:"
        echo "    enable_gateway_service_routing: true"
        echo "    mutation_admission_limit_per_caller: 5000"
        echo "  openshell.drivers.kubernetes:"
        echo "    allowed_pod_labels: [\"openclaw.dev/*\", \"app.kubernetes.io/name\", \"app.kubernetes.io/managed-by\"]"
        # The chart has no value for the supervisor's RuntimeClass; pass it through.
        [ -n "$RUNTIME_CLASS" ] && echo "    supervisor_runtime_class_name: $RUNTIME_CLASS"
    } >"$WORKDIR/values.yaml"

    log "installing $RELEASE into $NAMESPACE"
    if helm upgrade --install "$RELEASE" "$WORKDIR/openshell/deploy/helm/openshell" \
        -n "$NAMESPACE" -f "$WORKDIR/values.yaml" --wait --timeout 10m >"$WORKDIR/helm.log" 2>&1; then
        record G0 PASS "Gateway installs with OCE managed-mode values" "$OPENSHELL_REF"
    else
        record G0 FAIL "Gateway installs with OCE managed-mode values" "$(tail -3 "$WORKDIR/helm.log" | tr '\n' ' ')"
    fi

    mkdir -p "$WORKDIR/tls"
    for key in ca.crt tls.crt tls.key; do
        "$KUBECTL" -n "$NAMESPACE" get secret openshell-client-tls -o json \
            | jq -r --arg k "$key" '.data[$k]' | base64 -d >"$WORKDIR/tls/$key"
    done
    "$KUBECTL" -n "$NAMESPACE" port-forward "svc/$RELEASE" "$LOCAL_PORT:8080" >"$WORKDIR/pf.log" 2>&1 &
    pf_pid=$!
    sleep 3
fi

# ---- 2. RPC checks, in the order OCE uses them -------------------------------

# G1: health and gateway info (OCE checks both before using a Backend)
if call OpenShell/Health '{}' >/dev/null && info=$(call OpenShell/GetGatewayInfo '{}'); then
    record G1 PASS "Health and GetGatewayInfo" "$(jq -r '.gatewayVersion // "?"' <<<"$info")"
else
    record G1 FAIL "Health and GetGatewayInfo"
fi

# G2: managed workspace (the driver creates its namespace with the first sandbox)
if call OpenShell/CreateWorkspace "{\"name\": \"$WORKSPACE\", \"labels\": {\"openclaw.dev/qualification\": \"true\"}, \"request_id\": \"x\"}" >/dev/null \
    && call OpenShell/GetWorkspace "{\"name\": \"$WORKSPACE\"}" >/dev/null; then
    record G2 PASS "CreateWorkspace / GetWorkspace" "$WORKSPACE"
else
    record G2 FAIL "CreateWorkspace / GetWorkspace"
fi

# G3: an empty workspace has no explicit members (OCE refuses one that does)
if members=$(call OpenShell/ListWorkspaceMembers "{\"workspace_scope\": $(ws)}"); then
    record G3 PASS "ListWorkspaceMembers" "$(jq -r '(.members // []) | length' <<<"$members") members"
else
    record G3 FAIL "ListWorkspaceMembers"
fi

# G4: driver_config must be refused when allowDriverConfig is false. The block
# is keyed by driver name; blocks for other drivers are dropped, not refused.
# (Sandbox names are capped at 19 characters, so keep this one short; a name
# refusal would otherwise look like a pass.)
if call OpenShell/CreateSandbox "$(jq -n --argjson ws "$(ws)" --arg img "$TEST_IMAGE" \
    '{workspace_scope: $ws, name: "ocequal-drvcfg", request_id: "x",
      spec: {template: {image: $img, driver_config: {kubernetes: {namespace: "kube-system"}}}}}')" >/dev/null 2>&1; then
    if [ "$DRY_RUN" = 1 ]; then
        record G4 PASS "CreateSandbox with driver_config is refused" "dry run"
    else
        record G4 FAIL "CreateSandbox with driver_config is refused" "it was accepted"
        call OpenShell/DeleteSandbox "{\"workspace_scope\": $(ws), \"name\": \"ocequal-drvcfg\", \"allow_missing\": true, \"request_id\": \"x\"}" >/dev/null
    fi
elif grep -qi "driver.config" "$WORKDIR/last-error"; then
    record G4 PASS "CreateSandbox with driver_config is refused" "$(sed -n 's/^ *Message: //p' "$WORKDIR/last-error" | head -1)"
else
    record G4 FAIL "CreateSandbox with driver_config is refused" "refused for another reason"
fi

# G5: sandbox with OCE-style labels and a Landlock hard requirement
create_body=$(jq -n --argjson ws "$(ws)" --arg name "$SANDBOX" --arg img "$TEST_IMAGE" '{
  workspace_scope: $ws, name: $name, request_id: "x",
  labels: {"openclaw.dev/agent": "qualification"},
  spec: {
    environment: {OCE_QUAL: "1"},
    template: {image: $img, labels: {"app.kubernetes.io/name": "ocequal"},
               resources: {requests: {cpu: "100m", memory: "128Mi"}, limits: {memory: "512Mi"}}},
    policy: {version: 1,
             filesystem: {read_write: ["/sandbox"], read_only: ["/usr", "/etc"]},
             landlock: {compatibility: "hard_requirement"},
             process: {run_as_user: "1000", run_as_group: "1000"}}
  }}')
if call OpenShell/CreateSandbox "$create_body" >/dev/null && wait_phase READY; then
    if [ "$DRY_RUN" = 1 ] || "$KUBECTL" get namespace "$managed_ns" >/dev/null 2>&1; then
        record G5 PASS "CreateSandbox reaches READY with Landlock hard_requirement" "in managed namespace $managed_ns"
    else
        record G5 FAIL "CreateSandbox reaches READY with Landlock hard_requirement" "READY, but no namespace $managed_ns"
    fi
else
    record G5 FAIL "CreateSandbox reaches READY with Landlock hard_requirement" \
        "phase=$(sandbox_field '.sandbox.status.phase // "?"' 2>/dev/null)"
fi

# G6: Kata in effect for both workload and supervisor pods
if [ -z "$RUNTIME_CLASS" ]; then
    record G6 SKIP "Sandbox and supervisor run under RUNTIME_CLASS" "RUNTIME_CLASS not set"
elif [ "$DRY_RUN" = 1 ]; then
    record G6 SKIP "Sandbox and supervisor run under RUNTIME_CLASS" "dry run"
else
    classes=$("$KUBECTL" get pods -n "$managed_ns" -o json \
        | jq -r '.items[] | "\(.metadata.name)=\(.spec.runtimeClassName // "none")"' | tr '\n' ' ')
    sup=$("$KUBECTL" get pods -A -l openshell.ai/boundary-role=supervisor -o json \
        | jq -r '.items[] | .spec.runtimeClassName // "none"' | sort -u | tr '\n' ' ')
    if [ -n "$classes" ] && ! grep -qv "=$RUNTIME_CLASS" <<<"$(tr ' ' '\n' <<<"$classes" | sed '/^$/d')" \
        && [ "$(echo $sup)" = "$RUNTIME_CLASS" ]; then
        record G6 PASS "Sandbox and supervisor run under RUNTIME_CLASS" "$RUNTIME_CLASS"
    else
        record G6 FAIL "Sandbox and supervisor run under RUNTIME_CLASS" "workload: $classes supervisors: $sup"
    fi
fi

# G7: ExecSandbox (OCE writes workspace files over exec stdin)
if out=$(call OpenShell/ExecSandbox "$(jq -n --argjson ws "$(ws)" --arg sbx "$SANDBOX" \
    '{workspace_scope: $ws, sandbox: $sbx, command: ["sh", "-c", "echo ocequal > /sandbox/ocequal.txt && cat /sandbox/ocequal.txt"],
      execution_timeout: "30s", request_id: "x"}')") && { [ "$DRY_RUN" = 1 ] || grep -q "b2NlcXVhbA\|ocequal" <<<"$out"; }; then
    record G7 PASS "ExecSandbox writes and reads /sandbox"
else
    record G7 FAIL "ExecSandbox writes and reads /sandbox"
fi

# G8: service routing (OCE exposes the harness through the gateway)
if call OpenShell/ExposeService "$(jq -n --argjson ws "$(ws)" --arg sbx "$SANDBOX" \
        '{workspace_scope: $ws, sandbox: $sbx, name: "app", target_port: 8443, domain: true, request_id: "x"}')" >/dev/null \
    && svc=$(call OpenShell/GetService "{\"workspace_scope\": $(ws), \"sandbox\": \"$SANDBOX\", \"name\": \"app\"}"); then
    record G8 PASS "ExposeService / GetService with gateway service routing" "$(jq -r '.gatewayUrl // .url // ""' <<<"$svc")"
    call OpenShell/DeleteService "{\"workspace_scope\": $(ws), \"sandbox\": \"$SANDBOX\", \"name\": \"app\"}" >/dev/null
else
    record G8 FAIL "ExposeService / GetService with gateway service routing"
fi

# G9: live policy update (OCE applies network grants this way)
policy_update=$(jq -n --argjson ws "$(ws)" --arg sbx "$SANDBOX" '{
  workspace_scope: $ws, sandbox: $sbx, request_id: "x",
  policy: {version: 1,
           filesystem: {read_write: ["/sandbox"], read_only: ["/usr", "/etc"]},
           landlock: {compatibility: "hard_requirement"},
           process: {run_as_user: "1000", run_as_group: "1000"},
           network_policies: {docs: {name: "docs",
             endpoints: [{host: "docs.openshell.ai", port: 443, protocol: "rest", access: "NETWORK_ACCESS_PRESET_READ_ONLY"}],
             binaries: [{path: "/usr/bin/curl"}]}}}}')
# (The host must differ from G10's provider endpoint: the gateway refuses a
# sandbox rule and a provider profile that both claim the same endpoint.)
if call OpenShell/UpdateConfig "$policy_update" >/dev/null \
    && call OpenShell/GetSandboxPolicyStatus "{\"workspace_scope\": $(ws), \"sandbox\": \"$SANDBOX\"}" >/dev/null; then
    record G9 PASS "UpdateConfig live network policy + GetSandboxPolicyStatus"
else
    record G9 FAIL "UpdateConfig live network policy + GetSandboxPolicyStatus"
fi

# G10: provider lifecycle (OCE's Credential Proxy creates, attaches, detaches).
# Profiles aren't loaded by default; OCE imports its own, so we do the same.
profile_body=$(jq -n --argjson ws "$(ws)" --arg id "$PROFILE" '{
  workspace_scope: $ws, request_id: "x",
  profiles: [{source: "qualify-gateway.sh", profile: {
    id: $id, display_name: "OCE qualification inference", category: "PROVIDER_PROFILE_CATEGORY_INFERENCE",
    inference_capable: true,
    credentials: [{name: "api_key", env_vars: ["NVIDIA_API_KEY"], required: true,
                   auth_style: "bearer", header_name: "authorization"}],
    endpoints: [{host: "integrate.api.nvidia.com", port: 443, protocol: "rest",
                 access: "NETWORK_ACCESS_PRESET_READ_WRITE", enforcement: "NETWORK_ENFORCEMENT_MODE_ENFORCE"}],
    binaries: [{path: "/usr/bin/curl"}]}}]}')
provider_body=$(jq -n --argjson ws "$(ws)" --arg name "$PROVIDER" --arg type "$PROFILE" --arg w "$WORKSPACE" '{
  workspace_scope: $ws, request_id: "x",
  provider: {metadata: {name: $name}, type: $type, profile_workspace: $w,
             credentials: {NVIDIA_API_KEY: "ocequal-not-a-real-key"}}}')
rv=$(sandbox_field '.sandbox.metadata.resourceVersion // "0"' 2>/dev/null || echo 0)
vault_before=""
if [ -n "$VAULT_ADDR" ] && [ -n "$VAULT_VERIFY_ADDR" ] && [ "$DRY_RUN" != 1 ]; then
    vault_before=$(vault_keys) || vault_before=""
fi
if call OpenShell/ImportProviderProfiles "$profile_body" >/dev/null \
    && call OpenShell/CreateProvider "$provider_body" >/dev/null \
    && call OpenShell/AttachSandboxProvider "{\"workspace_scope\": $(ws), \"sandbox\": \"$SANDBOX\", \"provider\": \"$PROVIDER\", \"expected_resource_version\": ${rv:-0}, \"request_id\": \"x\"}" >/dev/null \
    && call OpenShell/GetSandboxProviderStatus "{\"workspace_scope\": $(ws), \"sandbox\": \"$SANDBOX\", \"provider\": \"$PROVIDER\"}" >/dev/null; then
    record G10 PASS "ImportProviderProfiles / CreateProvider / AttachSandboxProvider / GetSandboxProviderStatus"
else
    record G10 FAIL "ImportProviderProfiles / CreateProvider / AttachSandboxProvider / GetSandboxProviderStatus"
fi

# G11: with OpenShell's Vault credential driver, the key lands in Vault
if [ -z "$VAULT_ADDR" ]; then
    record G11 SKIP "Provider credential stored through the Vault credential driver" "VAULT_ADDR not set"
elif [ "$DRY_RUN" = 1 ]; then
    record G11 SKIP "Provider credential stored through the Vault credential driver" "dry run"
elif [ -z "$VAULT_VERIFY_ADDR" ] || [ -z "$VAULT_VERIFY_TOKEN_FILE" ]; then
    record G11 SKIP "Provider credential stored through the Vault credential driver" \
        "driver enabled; set VAULT_VERIFY_ADDR and VAULT_VERIFY_TOKEN_FILE to confirm the key in Vault"
elif [ -z "$vault_before" ]; then
    record G11 FAIL "Provider credential stored through the Vault credential driver" "could not list $VAULT_MOUNT at $VAULT_VERIFY_ADDR"
else
    vault_after=$(vault_keys)
    if [ "${vault_after:-0}" -gt "$vault_before" ]; then
        record G11 PASS "Provider credential stored through the Vault credential driver" \
            "$VAULT_MOUNT/openshell/provider-credentials: $vault_before -> $vault_after keys"
    else
        record G11 FAIL "Provider credential stored through the Vault credential driver" \
            "no new key under $VAULT_MOUNT/openshell/provider-credentials ($vault_before -> ${vault_after:-?})"
    fi
fi

# G12: stop -> UpdateSandbox -> start keeps the sandbox and its files (OCE redeploy)
rv=$(sandbox_field '.sandbox.metadata.resourceVersion // "0"' 2>/dev/null || echo 0)
call OpenShell/DetachSandboxProvider "{\"workspace_scope\": $(ws), \"sandbox\": \"$SANDBOX\", \"provider\": \"$PROVIDER\", \"expected_resource_version\": ${rv:-0}, \"request_id\": \"x\"}" >/dev/null \
    || record G12a FAIL "DetachSandboxProvider"
if call OpenShell/StopSandbox "{\"workspace_scope\": $(ws), \"name\": \"$SANDBOX\", \"request_id\": \"x\"}" >/dev/null \
    && wait_phase STOPPED; then
    rv=$(sandbox_field '.sandbox.metadata.resourceVersion // "0"' 2>/dev/null || echo 0)
    if call SandboxUpdates/UpdateSandbox "{\"workspace_scope\": $(ws), \"name\": \"$SANDBOX\", \"environment\": {\"values\": {\"OCE_QUAL\": \"2\"}}, \"expected_resource_version\": ${rv:-0}, \"request_id\": \"x\"}" >/dev/null \
        && call OpenShell/StartSandbox "{\"workspace_scope\": $(ws), \"name\": \"$SANDBOX\", \"request_id\": \"x\"}" >/dev/null \
        && wait_phase READY; then
        env_now=$(sandbox_field '.sandbox.spec.environment.OCE_QUAL // ""' 2>/dev/null)
        file=$(call OpenShell/ExecSandbox "$(jq -n --argjson ws "$(ws)" --arg sbx "$SANDBOX" \
            '{workspace_scope: $ws, sandbox: $sbx, command: ["cat", "/sandbox/ocequal.txt"], execution_timeout: "30s", request_id: "x"}')")
        if [ "$DRY_RUN" = 1 ] || { [ "$env_now" = 2 ] && grep -q "b2NlcXVhbA\|ocequal" <<<"$file"; }; then
            record G12 PASS "Stop / UpdateSandbox / Start keeps identity and /sandbox files"
        else
            record G12 FAIL "Stop / UpdateSandbox / Start keeps identity and /sandbox files" "env OCE_QUAL=$env_now, file kept: $(grep -c ocequal <<<"$file")"
        fi
    else
        record G12 FAIL "Stop / UpdateSandbox / Start keeps identity and /sandbox files" "update or start refused (is OPENSHELL_ENABLE_SANDBOX_UPDATES honoured?)"
    fi
else
    record G12 FAIL "Stop / UpdateSandbox / Start keeps identity and /sandbox files" "stop did not reach STOPPED"
fi

# G13: logs (OCE reads sandbox logs for agent diagnostics)
if call OpenShell/GetSandboxLogs "{\"workspace_scope\": $(ws), \"sandbox\": \"$SANDBOX\", \"lines\": 50}" >/dev/null; then
    record G13 PASS "GetSandboxLogs"
else
    record G13 FAIL "GetSandboxLogs"
fi

# G14: teardown in OCE's order: sandbox, provider, workspace (namespace removed)
call OpenShell/DeleteSandbox "{\"workspace_scope\": $(ws), \"name\": \"$SANDBOX\", \"allow_missing\": true, \"request_id\": \"x\"}" >/dev/null
call OpenShell/DeleteProvider "{\"workspace_scope\": $(ws), \"name\": \"$PROVIDER\", \"allow_missing\": true, \"request_id\": \"x\"}" >/dev/null
call OpenShell/DeleteProviderProfile "{\"workspace_scope\": $(ws), \"id\": \"$PROFILE\", \"request_id\": \"x\"}" >/dev/null
if [ "$DRY_RUN" != 1 ]; then
    deadline=$((SECONDS + WAIT_SECS))
    while [ $SECONDS -lt $deadline ] && call OpenShell/GetSandbox "{\"workspace_scope\": $(ws), \"name\": \"$SANDBOX\"}" >/dev/null 2>&1; do sleep 5; done
fi
if call OpenShell/DeleteWorkspace "{\"name\": \"$WORKSPACE\", \"allow_missing\": true, \"request_id\": \"x\"}" >/dev/null; then
    gone=yes
    if [ "$DRY_RUN" != 1 ]; then
        "$KUBECTL" wait --for=delete "namespace/$managed_ns" --timeout="${WAIT_SECS}s" >/dev/null 2>&1 || gone=no
    fi
    if [ "$gone" = yes ]; then
        record G14 PASS "DeleteSandbox / DeleteProvider / DeleteWorkspace removes the namespace"
    else
        record G14 FAIL "DeleteSandbox / DeleteProvider / DeleteWorkspace removes the namespace" "$managed_ns still present"
    fi
else
    record G14 FAIL "DeleteSandbox / DeleteProvider / DeleteWorkspace removes the namespace"
fi

# ---- 3. report ---------------------------------------------------------------

[ "$DRY_RUN" = 1 ] && exit 0

{
    echo "# OCE gateway qualification: $OPENSHELL_REF"
    echo
    echo "- Date: $(date -u +%Y-%m-%dT%H:%MZ)"
    echo "- Cluster: $("$KUBECTL" config current-context 2>/dev/null || echo unknown)"
    echo "- Gateway: \`$GATEWAY_IMAGE\`"
    echo "- Supervisor: \`$SUPERVISOR_IMAGE\`"
    echo "- Sandbox runtime: \`$SANDBOX_RUNTIME_IMAGE\`"
    echo "- Test workload: \`$TEST_IMAGE\`"
    echo "- RuntimeClass: ${RUNTIME_CLASS:-cluster default}"
    echo "- Vault credential driver: ${VAULT_ADDR:-not enabled}"
    echo
    echo "| Check | Result | What | Detail |"
    echo "|---|---|---|---|"
    printf '%s\n' "${results[@]}"
    echo
    echo "Failures: $failures"
} >"$REPORT"
[ -s "$WORKDIR/grpc-errors.log" ] && cp "$WORKDIR/grpc-errors.log" "${REPORT%.md}-grpc-errors.log"
log "report written to $REPORT"
[ "$failures" -eq 0 ]
