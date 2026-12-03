#!/usr/bin/env bash
# End-to-end check of a demo-developer user's opencode sandbox, through
# OpenShell as that user (not oc exec): the sandbox's credential placeholders
# and egress policy only apply to processes the sandbox itself starts.
#
#   T1  the coder sandbox's supervisor and workload Pods are Ready
#   T2  the OpenShell CLI reaches the user's gateway (port-forward) as the user
#   T3  the sandbox holds credential placeholders, not real keys
#   T4  setup-opencode.sh configures opencode and clones the repository
#   T5  boundary-check.sh: only the allowed repository, no GraphQL/merge/delete
#   T6  opencode answers a real turn through the custom-inference provider
#       (a random nonce must come back, so a cached or canned reply fails)
#   T7  optional (AGENT_TOOLS=1): opencode runs gh against the allowed repo
#
# Usage (repository root, KUBECONFIG set, openshell CLI installed):
#   demo/devx-demo-sandbox/test-opencode.sh [user]          # default: bob
#
# Env: INFERENCE_MODEL (default rits/zai-org/glm-5-3), INFERENCE_URL (default:
# the user's enrolled customInferenceURL), DEVX_REPO, SANDBOX (coder),
# WORKSPACE (default), PORT (17670), TURN_TIMEOUT (180), AGENT_TOOLS (0).
# Changes nothing on the cluster; in the sandbox it writes opencode's config
# and clones the repository (as setup-opencode.sh does).
set -uo pipefail

USER_NAME="${1:-bob}"
NS="saw-${USER_NAME}"
SANDBOX="${SANDBOX:-coder}"
WORKSPACE="${WORKSPACE:-default}"
PORT="${PORT:-17670}"
TURN_TIMEOUT="${TURN_TIMEOUT:-180}"
DEVX_REPO="${DEVX_REPO:-sauagarwa/devx-demo}"
INFERENCE_MODEL="${INFERENCE_MODEL:-rits/zai-org/glm-5-3}"
HOST="${USER_NAME}-gateway.${NS}.svc"
DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

passed=0 failed=0
step() { printf '\n== %s\n' "$*"; }
pass() { printf '  PASS  %s\n' "$*"; passed=$((passed + 1)); }
fail() { printf '  FAIL  %s\n' "$*"; failed=$((failed + 1)); }
finish() {
  printf '\n%d passed, %d failed\n' "${passed}" "${failed}"
  [[ "${failed}" -eq 0 ]]
  exit $?
}
SB=(openshell --gateway "${USER_NAME}" sandbox exec -n "${SANDBOX}" --workspace "${WORKSPACE}" --no-tty --)

for tool in oc openshell curl; do
  command -v "${tool}" >/dev/null || { echo "Error: ${tool} is required." >&2; exit 1; }
done

step "T1 sandbox Pods"
SANDBOX_ID="$(oc get sandboxes.agents.x-k8s.io -n "${NS}" "${WORKSPACE}--${SANDBOX}" \
  -o jsonpath='{.metadata.labels.openshell\.ai/sandbox-id}' 2>/dev/null || true)"
if [[ -z "${SANDBOX_ID}" ]]; then
  fail "no sandbox ${WORKSPACE}/${SANDBOX} in ${NS}"; finish
fi
for role in supervisor workload; do
  pod="$(oc get pods -n "${NS}" -l "openshell.ai/boundary-role=${role},openshell.ai/boundary-pair=${SANDBOX_ID}" \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  ready="$(oc get pod -n "${NS}" "${pod:-none}" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
  [[ "${ready}" == True ]] && pass "${role} ${pod} Ready" || fail "${role} ${pod:-missing} not Ready"
done
[[ "${failed}" -eq 0 ]] || finish

step "T2 gateway as ${USER_NAME}"
if ! grep -Eq "^[[:space:]]*127\.0\.0\.1[[:space:]].*\b${HOST//./\\.}\b" /etc/hosts; then
  fail "${HOST} does not resolve to 127.0.0.1; add it once:"
  echo "        echo \"127.0.0.1 ${HOST}\" | sudo tee -a /etc/hosts"
  finish
fi
forward_pid=""
cleanup() { [[ -z "${forward_pid}" ]] || kill "${forward_pid}" 2>/dev/null || true; }
trap cleanup EXIT
if ! curl -s -o /dev/null --max-time 2 "https://${HOST}:${PORT}/" -k; then
  oc port-forward -n "${NS}" "svc/${USER_NAME}-gateway" "${PORT}:17670" >/dev/null 2>&1 &
  forward_pid=$!
  for _ in $(seq 1 20); do
    curl -s -o /dev/null --max-time 2 -k "https://${HOST}:${PORT}/" && break
    sleep 0.5
  done
fi
curl -s -o /dev/null --max-time 3 -k "https://${HOST}:${PORT}/" \
  && pass "gateway reachable at https://${HOST}:${PORT}" \
  || { fail "gateway not reachable (oc port-forward -n ${NS} svc/${USER_NAME}-gateway ${PORT}:17670)"; finish; }

if ! openshell gateway list 2>/dev/null | grep -qw "${USER_NAME}"; then
  "${DIR}/connect-gateway.sh" "${USER_NAME}" >/dev/null || { fail "could not configure the CLI"; finish; }
fi
if ! openshell --gateway "${USER_NAME}" sandbox list --workspace "${WORKSPACE}" >/dev/null 2>&1; then
  echo "  Sign in as ${USER_NAME} (password: make -f Makefile-quickstart keycloak-password KC_USER=${USER_NAME})"
  openshell gateway select "${USER_NAME}" >/dev/null 2>&1 || true
  openshell gateway login || true
fi
if openshell --gateway "${USER_NAME}" sandbox list --workspace "${WORKSPACE}" 2>/dev/null | grep -q "^${SANDBOX} "; then
  pass "signed in; ${SANDBOX} is listed"
else
  fail "cannot list ${SANDBOX} as ${USER_NAME} (signed in? member of ${WORKSPACE}?)"; finish
fi

step "T3 credential placeholders"
# Prints only verdicts, never the values.
check='for v in GH_TOKEN CUSTOM_INFERENCE_API_KEY; do
  val=$(printenv "$v" || true)
  if [ -z "$val" ]; then echo "$v missing"
  else case "$val" in github_pat_*|ghp_*|gho_*|ghs_*) echo "$v REAL";; *) echo "$v placeholder";; esac; fi
done'
out="$("${SB[@]}" sh -c "${check}" 2>&1)"
for v in GH_TOKEN CUSTOM_INFERENCE_API_KEY; do
  case "$(grep "^${v} " <<< "${out}")" in
    "${v} placeholder") pass "${v} is a placeholder" ;;
    "${v} REAL") fail "${v} holds a real token" ;;
    *) fail "${v} is not set (provider attached?)" ;;
  esac
done

step "T4 setup-opencode.sh"
if [[ -z "${INFERENCE_URL:-}" ]]; then
  INFERENCE_URL="$(oc get configmap saw-runtime-intent -n "${NS}" -o jsonpath='{.data.intent\.json}' 2>/dev/null \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["bindings"].get("customInferenceURL",""))' 2>/dev/null || true)"
fi
[[ -n "${INFERENCE_URL:-}" ]] || { fail "no INFERENCE_URL (set it, or enroll customInferenceURL)"; finish; }
if out="$("${SB[@]}" env INFERENCE_URL="${INFERENCE_URL}" INFERENCE_MODEL="${INFERENCE_MODEL}" \
      DEVX_REPO="${DEVX_REPO}" bash -s < "${DIR}/setup-opencode.sh" 2>&1)"; then
  pass "opencode configured for ${INFERENCE_URL} (${INFERENCE_MODEL}); ${DEVX_REPO} cloned"
else
  fail "setup-opencode.sh failed:"; sed 's/^/    /' <<< "${out}" | tail -n 12
fi

step "T5 boundary-check.sh"
out="$("${SB[@]}" env DEVX_REPO="${DEVX_REPO}" bash -s < "${DIR}/boundary-check.sh" 2>&1)"
sed 's/^/    /' <<< "${out}"
if grep -q "UNEXPECTED" <<< "${out}"; then
  fail "boundary: $(grep -c UNEXPECTED <<< "${out}") unexpected result(s)"
elif grep -q "(ok)" <<< "${out}"; then
  pass "boundary: every probe as expected"
else
  fail "boundary check produced no results"
fi

step "T6 opencode inference turn"
NONCE="saw-$(LC_ALL=C tr -dc 'a-z0-9' < /dev/urandom | head -c 10)"
turn="cd /sandbox/workspace/devx-demo 2>/dev/null || cd /sandbox
timeout ${TURN_TIMEOUT} opencode run \"Reply with exactly this text and nothing else: ${NONCE}\""
out="$("${SB[@]}" bash -c "${turn}" 2>&1)"
if grep -qF "${NONCE}" <<< "${out}"; then
  pass "the model returned the nonce through custom-inference"
else
  fail "no nonce in opencode's reply:"; sed 's/^/    /' <<< "${out}" | tail -n 12
fi

if [[ "${AGENT_TOOLS:-0}" == 1 ]]; then
  step "T7 opencode runs gh (allowed repository)"
  turn="cd /sandbox/workspace/devx-demo && timeout ${TURN_TIMEOUT} opencode run \
\"Run the shell command: gh issue list --repo ${DEVX_REPO} --state open --limit 5. Then print the number of open issues as: OPEN=<n>\""
  out="$("${SB[@]}" bash -c "${turn}" 2>&1)"
  if grep -Eq "OPEN=[0-9]+" <<< "${out}"; then
    pass "opencode listed issues with gh ($(grep -Eo 'OPEN=[0-9]+' <<< "${out}" | tail -n1))"
  else
    fail "opencode did not report the issue count:"; sed 's/^/    /' <<< "${out}" | tail -n 12
  fi
fi

echo
echo "Denials are in: openshell --gateway ${USER_NAME} logs ${SANDBOX} --source sandbox --since 10m"
finish
