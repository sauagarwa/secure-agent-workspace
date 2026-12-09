# OCE-1: Qualify the Red Hat OpenShell gateway for OCE managed mode

Story OCE-1 of the "Support OpenClaw Enterprise (OCE) in the SAW pattern"
epic. It decides which OpenShell gateway build the `oce` branch deploys. Every
other story depends on it.

| | |
|---|---|
| Status | **Done.** Source checks pass; the live run on OpenShift 4.22 passes all 15 checks, with Kata and the Vault credential driver. |
| Recommendation | Use the Red Hat build **`v0.1.11-rhaiv.2`** (images below). Nothing found so far requires falling back to upstream. |
| Date | 2026-12-08 |
| OCE version checked | `openclaw/openclaw-enterprise` commit `029d52e426` |

## Result

**Live run (OpenShift 4.22.22, Kubernetes 1.35.9): pass.** See
[live results](#live-results-2026-12-08). **Static checks: pass.** The Red Hat builds expose everything OCE's OpenShell
drivers call, with matching wire formats and the gateway settings OCE
configures. That includes SAW's current `v0.1.10-rhaiv.0`, not only the newer
`v0.1.11-rhaiv.*`. Managed mode is a configuration choice, not a missing feature.

SAW's current gateways run `workspace_mode = "shared"` because SAW gives each
user their own gateway. The `oce` branch runs one gateway in
`workspace_mode = "managed"`.

The live run confirmed on OpenShift:
- managed namespace creation under the restricted SCC;
- Landlock `hard_requirement`, also inside a Kata guest;
- workload and supervisor pods under the Kata RuntimeClass;
- stop/update/start keeping `/sandbox`;
- provider credentials stored in Vault by the gateway's Vault credential driver.

## Builds compared

| Build | Source | Commit | Notes |
|---|---|---|---|
| `v0.1.10-rhaiv.0` | `opendatahub-io/openshell` | `c2775b8` (2026-11-24) | What SAW pins today. Snapshot taken before upstream 0.1.11. |
| `v0.1.11-rhaiv.2` | `opendatahub-io/openshell` | `fd63bb7` (2026-12-08) | Latest Red Hat tag; ahead of upstream 0.1.11 (adds warm pools, prepared runtimes). |
| `v0.1.11` | `ai-openshell/openshell` | `2b03ec2` (2026-12-01) | The commit OCE pins and tests against. |

### Recommended images (`v0.1.11-rhaiv.2`, multi-arch indexes)

| Component | Reference |
|---|---|
| Gateway | `quay.io/opendatahub/odh-openshell-gateway@sha256:327d281264f7b14deb36a7fee460e9aa0ba96133025aad00be56d9abf2475e9d` |
| Supervisor | `quay.io/opendatahub/odh-openshell-supervisor@sha256:8d128fe6875cf5524e85c63518cb9c70ef258648277897f535d1facd20adb9e8` |
| Sandbox runtime | `quay.io/opendatahub/odh-openshell-sandbox@sha256:253931dfb84e6c89c3a82b8255285517674ab804b6421f4736475b1abb0183b4` |
| Helm chart + protos | `opendatahub-io/openshell` tag `v0.1.11-rhaiv.2`, `deploy/helm/openshell` |

`v0.1.11-rhaiv.0` and `.1` exist too (Dec 4 and Dec 7). Pin by digest; tags in
this repo are rebuilt often.

## 1. RPCs

OCE talks to the gateway through a trimmed copy of the protos
(`apps/controller/src/backends/openshell/proto/gateway.proto`): 44 RPCs on
`openshell.v1.OpenShell` plus `openshell.v1.SandboxUpdates/UpdateSandbox`.

All 44 exist in all three builds. Grouped by the OCE driver that uses them:

| OCE driver | RPCs |
|---|---|
| Sandbox (managed harness) | `CreateWorkspace`, `GetWorkspace`, `DeleteWorkspace`, `CreateSandbox`, `GetSandbox`, `StopSandbox`, `StartSandbox`, `SandboxUpdates/UpdateSandbox`, `DeleteSandbox`, `ExecSandbox`, `ExposeService`, `GetService`, `DeleteService`, `UpdateConfig`, `GetSandboxConfig`, `GetSandboxLogs`, `CreateProvider`, `UpdateProvider`, `AttachSandboxProvider`, `DetachSandboxProvider`, `GetProvider`, `ListProviders`, `DeleteProvider`, `GetProviderProfile`, `DeleteProviderProfile` |
| Credential Proxy | `GetSandboxPolicyStatus`, `GetSandboxProviderStatus`, `ListSandboxes`, `ListProviderProfiles`, plus provider create/get/delete |
| OpenShell TokenService (custody in the gateway; not our plan) | `GetGatewayInfo`, `ListWorkspaceMembers`, `CreateSecret`, `GetSecret`, `UpdateSecret`, `DeleteSecret`, `RevealSecret`, `GetProviderCredentials`, `ConfigureProviderRefresh`, `RotateProviderCredential`, `GetProviderRefreshStatus`, `Import/UpdateProviderProfiles` |
| Everyone | `Health`, `GetDraftPolicy` |

## 2. Wire compatibility

I compared all 137 messages and 504 fields in OCE's trimmed proto against each
build's full protos, by field name, number, type and label. The result is
identical for all three builds. The only differences are deliberate choices on
OCE's side that don't affect the wire format:

- enums declared as `int32`;
- `WorkspaceMemberPresent` as a stand-in name for `WorkspaceMember`;
- three groups of fields OCE declares from a newer upstream commit: the
  `GetSandboxPolicyStatusResponse.loaded_*` fields, and
  `NetworkMiddlewareConfig.credential_authority`, `credential_connectors` and
  `execution_authority`. None of them is read or set by OCE's controller code
  outside tests, and unknown fields are ignored on the wire.

## 3. Gateway settings OCE depends on

OCE's settings come from `docs/snippets/openshell-quickstart/kubernetes/openshell-values.jq`
and `internal/occdev/openshell.go`. All of them exist in the source of all
three builds and render through each build's chart (checked with
`helm template`):

| Setting (Helm value → gateway TOML) | Why OCE needs it | In all builds |
|---|---|---|
| `server.drivers.kubernetes.workspaceMode: managed` → `workspace_mode = "managed"` | One Kubernetes namespace per OCE Namespace (`openshell-<gatewayId>-<workspace>`) | yes |
| `server.drivers.kubernetes.allowDriverConfig: false` | OCE never sends `driver_config`; refusing it closes a bypass | yes |
| `server.drivers.kubernetes.resourceAdmission.enabled: false` | OCE sends sizing in `template.resources` | yes |
| `server.extraEnv: OPENSHELL_ENABLE_SANDBOX_UPDATES=true` | Enables `UpdateSandbox` (redeploy in place, storage kept) | yes |
| `gatewayConfig."openshell.gateway".enable_gateway_service_routing: true` | Harness HTTP/WebSocket through the gateway | yes |
| `gatewayConfig."openshell.gateway".mutation_admission_limit_per_caller: 5000` | OCC is one caller making many mutations | yes |
| `gatewayConfig."openshell.drivers.kubernetes".allowed_pod_labels` | OCE labels harness pods (`openclaw.dev/*`, `app.kubernetes.io/*`) for NetworkPolicies | yes |
| `server.tls.enableMtls: true`, `pkiInitJob.enabled: true` | OCC authenticates with a management client certificate | yes |
| `server.sandboxJwt.gatewayId` | Gateway ID, also part of managed namespace names | yes |
| `server.workspaceStorageClass` | Storage for each sandbox's retained workspace | yes |
| `server.defaultRuntimeClassName: kata` → `default_runtime_class_name` | Kata for sandbox workloads (OCE no longer sets RuntimeClass itself) | yes |
| `gatewayConfig."openshell.drivers.kubernetes".supervisor_runtime_class_name: kata` | Kata for the supervisor too. **The chart has no value for this**, so pass it through `gatewayConfig`. | yes |
| `--enable-operator-auth`, `enable_workspace_secrets`, `enable_secret_reveal` | Only for OpenShell custody, which we are not using | yes |

The chart also has a preflight that fails the install unless the Agent
Sandbox CRDs (`agents.x-k8s.io`) are served. Agent Sandbox has to be installed
first (story OCE-4).

## 4. Vault: the gateway can store credentials in Vault

All three builds include `openshell-driver-vault`, a credential driver that
stores provider credentials in Vault KV (v1 or v2) using Vault Kubernetes auth.
The chart exposes it as `server.credentialDrivers.vault.*`:

```yaml
server:
  credentialDrivers:
    vault:
      enabled: true
      address: https://vault.vault.svc:8200
      mount: secret
      kvVersion: "2"
      authMethod: kubernetes
      role: openshell-gateway
      caConfigMapName: vault-ca
```

This fits the plan where OCE holds the credentials (`token_service: occ`):

- OCE's Credential Proxy creates providers through the normal API.
- With the Vault driver on, the gateway stores the values in Vault and keeps
  only handles in its database. The supervisor gets them from the gateway as
  usual.
- OCE checks for the default `openshell-driver-db-credstore` only when the
  gateway holds the credentials itself (OpenShell custody,
  `drivers/token-service/openshell/provider.ts`). That mode isn't part of our
  plan, so the Vault driver doesn't conflict with OCE here.

Combined with OCE's own Vault work (RFC PR #7743 / PR #7756), both OCE's copy
and the gateway's delivery copy can live in Vault. The live check covers the
gateway part (G11). Two limits:

- Values still enter through the API.
- OpenShell writes under its own key layout, so SAW's existing Vault paths
  aren't read directly.

Feeds into stories OCE-7 and OCE-8.

## Run the live check

`scripts/oce/qualify-gateway.sh` installs one gateway with the settings above
into a throwaway namespace. It drives the RPCs in the order OCE uses them,
writes a markdown report, and cleans up (`KEEP=1` keeps everything). On
OpenShift it applies the SCC overlay automatically.

Requirements:
- `oc` (or `kubectl`), `helm`, `grpcurl`, `jq`, `git`, `openssl`, `curl`
- a cluster with Agent Sandbox installed
- for Kata: install `charts/oce-kata` first. It creates `KataConfig`
  `oce-kata-pool` (the plain workers reboot one at a time) and the attachable
  RuntimeClass `oce-kata`. Around it, `scripts/oce/check-kata.sh` checks
  without changing anything:

  ```bash
  make install   # = make kata-install: operator, KVM preflight, apply chart, wait
  ```

  Or step by step:

  ```bash
  scripts/oce/check-kata.sh preflight            # OSC operator installed, KVM on every pool worker
  helm template charts/oce-kata | oc apply -f -  # or let Argo CD sync oce-kata
  scripts/oce/check-kata.sh verify               # waits for the rollout; exit 3 = still going, re-run
  ```

  Use `helm template | oc apply`, not `helm install`. A Helm release would
  clash with Argo CD owning the same objects once the pattern deploys them.

```bash
# defaults: Red Hat v0.1.11-rhaiv.2 images and chart
RUNTIME_CLASS=oce-kata STORAGE_CLASS=<rwo storage class> \
  scripts/oce/qualify-gateway.sh

# also exercise the Vault credential driver (VAULT_VERIFY_* lets G11 confirm the key)
RUNTIME_CLASS=oce-kata STORAGE_CLASS=<class> \
VAULT_ADDR=https://vault.vault.svc:8200 VAULT_ROLE=openshell-gateway VAULT_MOUNT=oce-qual \
VAULT_AUTH_MOUNT=kubernetes VAULT_CA_CONFIGMAP=vault-ca \
VAULT_VERIFY_ADDR=https://<vault route> VAULT_VERIFY_TOKEN_FILE=<file with a list-only token> \
  scripts/oce/qualify-gateway.sh

# today's SAW build, for comparison
OPENSHELL_REF=v0.1.10-rhaiv.0 \
GATEWAY_IMAGE=quay.io/opendatahub/odh-openshell-gateway@sha256:e4b89770ef55238cc45d9880614eda64b8ab9a76be5e6c81c63a350889eb0717 \
SUPERVISOR_IMAGE=quay.io/opendatahub/odh-openshell-supervisor@sha256:c2c8e9d3d19a1612074df0f637078064cff45b92d35c74b116a72fb503b3c1bc \
SANDBOX_RUNTIME_IMAGE=<v0.1.10-rhaiv.0 sandbox digest> \
RUNTIME_CLASS=oce-kata scripts/oce/qualify-gateway.sh
```

For the Vault run, Vault needs a Kubernetes auth role bound to the
`openshell-gateway` ServiceAccount in the test namespace, with write access
to the KV mount.

| Check | What it proves |
|---|---|
| G0 | The chart installs with OCE's managed-mode values (and Kata/Vault if set) |
| G1 | `Health`, `GetGatewayInfo` |
| G2 | `CreateWorkspace` in managed mode creates namespace `openshell-<gatewayId>-<workspace>` |
| G3 | `ListWorkspaceMembers` works (OCE refuses workspaces with explicit members) |
| G4 | A sandbox carrying `driver_config` is refused |
| G5 | A sandbox with OCE-style labels, resources and a Landlock `hard_requirement` policy reaches READY |
| G6 | Workload and supervisor pods run under `RUNTIME_CLASS` |
| G7 | `ExecSandbox` can write and read `/sandbox` (OCE uses this to seed workspace files) |
| G8 | `ExposeService` / `GetService` with gateway service routing |
| G9 | Live network policy change with `UpdateConfig`, then `GetSandboxPolicyStatus` |
| G10 | Provider create, attach and status (what OCE's Credential Proxy does) |
| G11 | With Vault on: the provider credential is stored as a Vault handle |
| G12 | Stop → `UpdateSandbox` (env change) → Start keeps the sandbox, its new spec and `/sandbox` files |
| G13 | `GetSandboxLogs` |
| G14 | Delete sandbox, provider, workspace; the managed namespace is removed |

The request bodies are checked against the real protos without a cluster:

```bash
git clone -q --depth 1 --branch v0.1.11-rhaiv.2 https://github.com/opendatahub-io/openshell.git /tmp/openshell
pip install grpcio-tools
python3 scripts/oce/check_requests.py /tmp/openshell/proto
```

That passes for `v0.1.10-rhaiv.0`, `v0.1.11-rhaiv.2` and upstream `v0.1.11`.

## Live results (2026-12-08)

Throwaway OpenShift 4.22.22 cluster:
- Kubernetes 1.35.9, x86_64 nodes, ODF Ceph RBD storage
- Agent Sandbox `v1beta1` installed
- workers are VMs on OpenShift Virtualization with nested virtualization

The gateway was `v0.1.11-rhaiv.2` with the images above, in managed mode with
mTLS.

Kata used OSC 1.13.1, already installed. `KataConfig` `oce-kata-pool` was
applied to the two plain workers; the rollout with reboots took about 9
minutes. RuntimeClass `oce-kata` was then added. The run used an earlier
version of the tooling that created these objects from a script. They now
come only from `charts/oce-kata`, and were re-applied from it with no change
to the `KataConfig` spec and no reboot.

Vault was SAW's Vault 2.2.2, used with a dedicated test setup:
- KV v2 mount `oce-qual`;
- a role on the existing `hub` Kubernetes auth mount, bound to the
  gateway's ServiceAccount;
- the OpenShift service CA as `vault-ca`.

Final run (run 8): `RUNTIME_CLASS=oce-kata`, Vault driver on, Vault
verification on.

| Check | Result | Detail |
|---|---|---|
| G0 install | PASS | Needs the OpenShift SCC overlay (below) |
| G1 health/info | PASS | Reports `0.1.11-rhaiv.2` |
| G2 workspace | PASS | |
| G3 members | PASS | 0 members |
| G4 `driver_config` refused | PASS | "caller driver config is disabled; a gateway administrator must enable allow_driver_config" |
| G5 sandbox READY + Landlock `hard_requirement` | PASS | In managed namespace `openshell-openshell-gateway-ocequal` |
| G6 Kata | PASS | Workload and supervisor pods on `oce-kata` |
| G7 exec into `/sandbox` | PASS | |
| G8 service routing | PASS | `https://ocequal--ocequal-sbx--app.openshell.localhost:8080/` |
| G9 live policy update | PASS | |
| G10 profile import + provider attach | PASS | |
| G11 Vault credential driver | PASS | New key under `oce-qual/openshell/provider-credentials` |
| G12 stop → `UpdateSandbox` → start | PASS | Spec change applied, `/sandbox` file kept |
| G13 logs | PASS | |
| G14 teardown | PASS | Managed namespace removed |

### What the live run taught us (carry into OCE-3 and OCE-5)

1. **The gateway needs the OpenShift SCC overlay.** The chart defaults (gateway
   UID 1000, `fsGroup: 1000`) are refused by `restricted-v2`. Drop the fixed
   UID and `fsGroup` the same way as the chart's `ci/values-openshift-scc.yaml`.
   The script does this automatically when it finds `route.openshift.io`.
   Sandbox UIDs need no setting: in managed mode the driver copies the
   OpenShift SCC annotations from the gateway's namespace onto each managed
   namespace.
2. **Managed namespaces are created lazily,** on the first sandbox in a
   workspace, not by `CreateWorkspace`. The name is
   `openshell-<gatewayId>-<workspace>`. `DeleteWorkspace` removes it.
3. **Mutating calls need a UUID `request_id`.** The gateway rejects anything
   that isn't a hyphenated UUID. OCE already sends UUIDs.
4. **Sandbox names are limited to 19 characters.** OCE's names (`oc-` plus a
   digest) stay under that. Our own tooling must too.
5. **Provider profiles must be imported first.** No built-in profile is loaded
   by default; OCE imports its own (`oce-*-runtime`) with
   `ImportProviderProfiles`.
6. **A sandbox network rule and a provider profile can't claim the same
   endpoint.** The attach fails with "network endpoint ambiguity validation
   failed". This is the same rule OCE documents for agent network rules vs.
   provider routes. It matters for OCE-9: governance-chart profiles and OCE's
   installation policy must not both list a host.
7. **Kata RuntimeClasses must carry `openshell.ai/sandbox-attachable=true`.**
   The operator owns its `kata` class, so we use a labelled copy, `oce-kata`
   (same handler, overhead and `kata-oc` node selector). `charts/oce-kata`
   creates it; `check-kata.sh verify` confirms it still matches the
   operator's class.
8. **The gateway never returns credential handles over its API.**
   `GetProvider` clears them. To confirm Vault storage, list
   `<mount>/metadata/openshell/provider-credentials/` in Vault (G11 does this
   with an optional list-only token). Deleting a provider removes its Vault
   secret shortly after the call returns.
9. **Vault wiring on OpenShift.** Validated Patterns' Vault uses the `hub`
   Kubernetes auth mount (`server.credentialDrivers.vault.kubernetesAuthMount`).
   Its certificate comes from the OpenShift service CA, so the gateway needs
   that CA as a ConfigMap with a `ca.crt` key. Every namespace's
   `openshift-service-ca.crt` ConfigMap has it.
10. **Managed mode gives the gateway wide cluster rights.** The chart's one
   cluster-wide role (named `...-node-reader-...`) lets the gateway create and
   delete namespaces, pods, Secrets, Services and NetworkPolicies, and create
   ServiceAccounts, in any namespace. That's inherent to managed mode. Count it
   in the threat model (OCE-16): the gateway is a cluster-level component.

## What this does not cover

- **A real OCE agent turn through the gateway.** That's story OCE-5. These
  checks cover the gateway side of the contract only.
- **Gateway RPC authorization per caller.** OCE's own docs list it as open
  qualification work: an agent gateway must not be able to call management
  RPCs.
- **Running two gateway replicas.** OCE assumes one worker and one gateway.

## Open items

1. Done: Kata (G6) and Vault (G11) passed in run 8. For a new cluster,
   Vault needs:
   - a KV v2 mount;
   - a policy with create/read/update/delete/list on it;
   - a Kubernetes auth role bound to the gateway's ServiceAccount;
   - the Vault CA as a ConfigMap with a `ca.crt` key.

   Story OCE-7 moves this into the pattern's Vault setup.
2. Confirm with the ODH OpenShell maintainers that `v0.1.11-rhaiv.*` is the
   line to track, and how often digests are expected to change.
3. Decide `sandboxUid`/`sandboxGid` for OpenShift. Leaving them empty
   worked in the live run, with the SCC range applied and a policy
   `run_as_user: "1000"`. Recheck with OCE's real harness image in OCE-5.
