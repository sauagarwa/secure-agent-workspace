#!/usr/bin/env bash
# Checks around charts/oce-kata, which is what installs Kata. This script
# creates nothing.
#
#   check-kata.sh preflight   before installing the chart: the OSC operator is
#                             installed and every Kata-pool worker has KVM
#   check-kata.sh verify      after installing it: wait until the KataConfig has
#                             rolled out and RuntimeClass oce-kata is usable
#
# Install between the two, through Argo CD (oce-kata in values-prod.yaml) or
# by hand: helm template charts/oce-kata | oc apply -f -
# The KataConfig reboots the pool's workers one at a time.
#
# verify exits 3 if the rollout is still going when WAIT_SECS runs out; run it
# again to keep waiting.
#
# Needs: oc (or kubectl) with cluster read access, jq. preflight reads each
# node's /dev/kvm and /proc/cpuinfo through its existing machine-config daemon,
# so it needs pods/exec in openshift-machine-config-operator.

set -uo pipefail

KUBECTL=${KUBECTL:-$(command -v oc || command -v kubectl || echo oc)}
OSC_NAMESPACE=${OSC_NAMESPACE:-openshift-sandboxed-containers-operator}
# Keep these three in step with charts/oce-kata/values.yaml.
KATACONFIG=${KATACONFIG:-oce-kata-pool}
RUNTIME_CLASS=${RUNTIME_CLASS:-oce-kata}
# Empty = the chart's default pool: plain workers (not control-plane/master).
KATA_NODE_SELECTOR=${KATA_NODE_SELECTOR:-}
WAIT_SECS=${WAIT_SECS:-2700}

log() { echo "[kata] $*" >&2; }
die() { echo "[kata] ERROR: $*" >&2; exit 1; }
k() { "$KUBECTL" "$@"; }

command -v jq >/dev/null || die "jq is required"
k whoami >/dev/null 2>&1 || die "not logged in to a cluster"

preflight() {
    local csv nodes node mcd probe
    csv=$(k get csv -n "$OSC_NAMESPACE" -o json 2>/dev/null \
        | jq -r '[.items[] | select(.metadata.name | startswith("sandboxed-containers-operator"))][0] | "\(.metadata.name) \(.status.phase)"')
    case "$csv" in
        *" Succeeded") log "OSC operator: ${csv% *}" ;;
        *) die "OSC operator not installed in $OSC_NAMESPACE (the values-prod.yaml clustergroup subscribes to it)" ;;
    esac

    if [ -n "$KATA_NODE_SELECTOR" ]; then
        nodes=$(k get nodes -l "$KATA_NODE_SELECTOR" -o name | sed 's#node/##')
    else
        nodes=$(k get nodes -l 'node-role.kubernetes.io/worker,!node-role.kubernetes.io/control-plane,!node-role.kubernetes.io/master' -o name | sed 's#node/##')
    fi
    [ -n "$nodes" ] || die "no nodes match the Kata pool selector"
    log "Kata pool: $(echo $nodes)"

    for node in $nodes; do
        mcd=$(k get pods -n openshift-machine-config-operator -l k8s-app=machine-config-daemon \
            --field-selector "spec.nodeName=$node" -o name | head -1)
        [ -n "$mcd" ] || die "$node: no machine-config-daemon pod to check KVM with"
        probe=$(k exec -n openshift-machine-config-operator "$mcd" -c machine-config-daemon -- \
            sh -c 'test -c /rootfs/dev/kvm && echo kvm; grep -m1 -o -E "\b(vmx|svm)\b" /rootfs/proc/cpuinfo' 2>/dev/null)
        if grep -q kvm <<<"$probe" && grep -qE 'vmx|svm' <<<"$probe"; then
            log "$node: KVM ok ($(grep -E 'vmx|svm' <<<"$probe"))"
        else
            die "$node: no KVM (needs /dev/kvm and vmx/svm; on VMs enable nested virtualization)"
        fi
    done
    log "preflight passed; install charts/oce-kata, then run: $0 verify"
}

verify() {
    local deadline s total ready failed in_progress rc
    k get kataconfig "$KATACONFIG" >/dev/null 2>&1 \
        || die "KataConfig $KATACONFIG not found; install charts/oce-kata first"

    deadline=$((SECONDS + WAIT_SECS))
    while :; do
        s=$(k get kataconfig "$KATACONFIG" -o json)
        total=$(jq -r '.status.kataNodes.nodeCount // 0' <<<"$s")
        ready=$(jq -r '.status.kataNodes.readyNodeCount // 0' <<<"$s")
        failed=$(jq -r '(.status.kataNodes.failedToInstall // []) | join(",")' <<<"$s")
        in_progress=$(jq -r '[.status.conditions[]? | select(.type == "InProgress")][0].status // "Unknown"' <<<"$s")

        [ -z "$failed" ] || die "Kata failed to install on: $failed (see: $KUBECTL get kataconfig $KATACONFIG -o yaml)"
        if [ "$total" -gt 0 ] && [ "$ready" = "$total" ] && [ "$in_progress" != True ]; then
            log "KataConfig $KATACONFIG: Kata installed on $ready/$total nodes"
            break
        fi
        if [ $SECONDS -ge $deadline ]; then
            log "still rolling out: $ready/$total nodes ready (InProgress=$in_progress). Run again to keep waiting."
            exit 3
        fi
        log "waiting: $ready/$total nodes ready (InProgress=$in_progress)"
        sleep 30
    done

    # The chart's class must match the operator's: same handler, overhead and
    # node selector, plus the label OpenShell requires.
    rc=$(k get runtimeclass "$RUNTIME_CLASS" -o json 2>/dev/null) || die "RuntimeClass $RUNTIME_CLASS not found"
    [ "$(jq -r '.metadata.labels["openshell.ai/sandbox-attachable"] // ""' <<<"$rc")" = true ] \
        || die "RuntimeClass $RUNTIME_CLASS lacks label openshell.ai/sandbox-attachable=true"
    shape='{handler, overhead, scheduling}'
    if [ "$(jq -cS "$shape" <<<"$rc")" != "$(k get runtimeclass kata -o json | jq -cS "$shape")" ]; then
        log "RuntimeClass $RUNTIME_CLASS differs from the operator's kata class:"
        diff <(k get runtimeclass kata -o json | jq -S "$shape") <(jq -S "$shape" <<<"$rc") >&2
        die "update runtimeClass in charts/oce-kata/values.yaml to match"
    fi
    log "RuntimeClass $RUNTIME_CLASS ok (matches kata, attachable)"
}

case "${1:-}" in
    preflight) preflight ;;
    verify) verify ;;
    *) echo "usage: $0 preflight|verify" >&2; exit 2 ;;
esac
