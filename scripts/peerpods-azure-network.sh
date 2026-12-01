#!/usr/bin/env bash
# Azure network for confidential peer pods on Azure Red Hat OpenShift (ARO).
#
# Peer pods run each kata-remote Pod as its own Azure confidential VM in the
# cluster's worker subnet (as the CoCo validated pattern does,
# ansible/azure-nat-gateway.yaml). Those VMs need egress (image pulls, the
# Trustee KBS route), so this creates, idempotently, a Standard public IP and a
# NAT gateway and associates it with the worker subnet:
#
#   <network RG>/peerpod-nat-gw-ip + peerpod-nat-gw -> <cluster VNet>/<worker subnet>
#
# Note: once associated, all workers' outbound traffic uses the NAT gateway's
# public IP instead of the cluster load balancer.
#
# Azure CLI runs in a short-lived Pod with the cluster's own credentials
# (kube-system/azure-credentials); the temporary namespace holding the
# credential copy is deleted afterwards. Prints the values peer-pods-cm needs
# (worker subnet and the cluster NSG).
#
# Env: SAW_PEERPODS_NAMESPACE (saw-peerpods-setup), SAW_PEERPODS_TAG (saw-peerpods).
# Removal: disassociate the NAT gateway from the worker subnet, then delete it
# and its public IP (both tagged purpose=${SAW_PEERPODS_TAG}).
set -euo pipefail

ns="${SAW_PEERPODS_NAMESPACE:-saw-peerpods-setup}"
tag="${SAW_PEERPODS_TAG:-saw-peerpods}"

platform="$(oc get infrastructure cluster -o jsonpath='{.status.platformStatus.type}')"
[ "$platform" = Azure ] || { echo "not an Azure cluster (platform: ${platform:-unknown})" >&2; exit 1; }
net_rg="$(oc get infrastructure cluster -o jsonpath='{.status.platformStatus.azure.networkResourceGroupName}')"
cluster_rg="$(oc get infrastructure cluster -o jsonpath='{.status.platformStatus.azure.resourceGroupName}')"
# The worker subnet and VNet, from a worker MachineSet.
ms="$(oc get machineset -n openshift-machine-api -o jsonpath='{.items[0].metadata.name}')"
vnet="$(oc get machineset -n openshift-machine-api "$ms" -o jsonpath='{.spec.template.spec.providerSpec.value.vnet}')"
subnet="$(oc get machineset -n openshift-machine-api "$ms" -o jsonpath='{.spec.template.spec.providerSpec.value.subnet}')"
[ -n "$net_rg" ] && [ -n "$vnet" ] && [ -n "$subnet" ] || { echo "could not read the cluster VNet and worker subnet" >&2; exit 1; }

cleanup() { oc delete namespace "$ns" --wait=false >/dev/null 2>&1 || true; }
trap cleanup EXIT
oc create namespace "$ns" >/dev/null 2>&1 || true
oc get secret -n kube-system azure-credentials -o json \
  | python3 -c 'import json,sys;d=json.load(sys.stdin);print(json.dumps({"apiVersion":"v1","kind":"Secret","metadata":{"name":"azc","namespace":sys.argv[1]},"data":d["data"]}))' "$ns" \
  | oc apply -f - >/dev/null

script=$(cat <<SH
set -eu
az login --service-principal -u "\$AZURE_CLIENT_ID" -p "\$AZURE_CLIENT_SECRET" --tenant "\$AZURE_TENANT_ID" -o none
az account set -s "\$AZURE_SUBSCRIPTION_ID"
rg=$net_rg; loc=\$AZURE_REGION; t="purpose=$tag"
az network public-ip show -g \$rg -n peerpod-nat-gw-ip -o none 2>/dev/null || az network public-ip create -g \$rg -n peerpod-nat-gw-ip -l \$loc --sku Standard --tags \$t -o none
az network nat gateway show -g \$rg -n peerpod-nat-gw -o none 2>/dev/null || az network nat gateway create -g \$rg -n peerpod-nat-gw -l \$loc --public-ip-addresses peerpod-nat-gw-ip --tags \$t -o none
cur=\$(az network vnet subnet show -g \$rg --vnet-name $vnet -n $subnet --query natGateway.id -o tsv)
case "\$cur" in */peerpod-nat-gw) ;; "") az network vnet subnet update -g \$rg --vnet-name $vnet -n $subnet --nat-gateway peerpod-nat-gw -o none ;; *) echo "worker subnet already has another NAT gateway: \$cur" >&2; exit 1 ;; esac
echo "RESULT natGateway=\$(az network vnet subnet show -g \$rg --vnet-name $vnet -n $subnet --query natGateway.id -o tsv | sed 's#.*/##')"
echo "RESULT AZURE_SUBNET_ID=\$(az network vnet subnet show -g \$rg --vnet-name $vnet -n $subnet --query id -o tsv)"
echo "RESULT AZURE_NSG_ID=\$(az network vnet subnet show -g \$rg --vnet-name $vnet -n $subnet --query networkSecurityGroup.id -o tsv)"
echo "RESULT AZURE_REGION=\$loc"
SH
)
oc create configmap -n "$ns" script --from-literal=run.sh="$script" >/dev/null
cat <<YAML | oc apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: az, namespace: $ns}
spec:
  restartPolicy: Never
  securityContext: {runAsNonRoot: true, seccompProfile: {type: RuntimeDefault}}
  containers:
  - name: az
    image: mcr.microsoft.com/azure-cli:latest
    command: [sh, /s/run.sh]
    env:
      - {name: HOME, value: /tmp}
      - {name: AZURE_CLIENT_ID, valueFrom: {secretKeyRef: {name: azc, key: azure_client_id}}}
      - {name: AZURE_CLIENT_SECRET, valueFrom: {secretKeyRef: {name: azc, key: azure_client_secret}}}
      - {name: AZURE_TENANT_ID, valueFrom: {secretKeyRef: {name: azc, key: azure_tenant_id}}}
      - {name: AZURE_SUBSCRIPTION_ID, valueFrom: {secretKeyRef: {name: azc, key: azure_subscription_id}}}
      - {name: AZURE_REGION, valueFrom: {secretKeyRef: {name: azc, key: azure_region}}}
    securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
    volumeMounts: [{name: s, mountPath: /s}]
  volumes: [{name: s, configMap: {name: script}}]
YAML
for _ in $(seq 1 120); do
  phase="$(oc get pod -n "$ns" az -o jsonpath='{.status.phase}' 2>/dev/null || true)"
  case "$phase" in Succeeded|Failed) break ;; esac; sleep 5
done
out="$(oc logs -n "$ns" az 2>&1 || true)"
[ "$phase" = Succeeded ] || { echo "$out" | tail -20 >&2; echo "Azure setup failed (pod $phase)" >&2; exit 1; }
echo "$out" | sed -n 's/^RESULT //p'
echo "AZURE_RESOURCE_GROUP=$cluster_rg"
