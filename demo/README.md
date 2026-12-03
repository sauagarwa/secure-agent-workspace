# Two-profile demo: setup

Plan: [docs/demo-two-profiles.md](../docs/demo-two-profiles.md).
Talk track: [BEATS.md](BEATS.md).

| User | Backend | Profile | Agent |
|---|---|---|---|
| `alice` | VM | `demo-assistant` | OpenClaw personal assistant over Mailpit, Mattermost and Radicale |
| `bob` | Container | `demo-developer` | opencode, limited to `sauagarwa/devx-demo` |

Prerequisites: the pattern installed (`./pattern.sh make install`), container
workspaces enabled (`overrides/saw-container-defaults.yaml`, and
`overrides/saw-container-demo.yaml` on a demo cluster), a custom-inference
endpoint (`docs/custom-inference.md`) with its model settings in
`secret/hub/inference`, Keycloak users `alice` and `bob`
(`make keycloak-add-users`), `oc` (cluster admin) and `helm`.

## Act 1: alice, personal assistant (VM)

```bash
scripts/demo-sources.sh install        # Mailpit, Mattermost, Radicale + routes in openshell-agents
scripts/demo-sources.sh profiles       # writes overrides/governance-profiles/{mailpit,mattermost,calendar}.yaml
git add overrides/governance-profiles && git commit -m "demo: source profiles" && git push
scripts/demo-sources.sh seed alice     # demo data, and alice's provider Secrets in Vault
scripts/demo-sources.sh values alice   # prints alice's overrides/saw-users.yaml entry
```

Add the printed entry (plus your inference host under `extraAllow`) to
`users:` in `overrides/saw-users.yaml`, push, and wait for `saw-alice`.
`seed` also copies `secret/hub/inference` to `secret/hub/saw-alice/inference`
when alice has none. Re-run `seed` to restore the fixtures; `verify` checks
them; `reset` removes only alice's demo data.

Logins for the source UIs (to show the data side by side) are in the Secret
`openshell-agents/saw-demo-sources-auth` (`user-alice`); the routes are
`https://{mailpit,mattermost,radicale}-ui-openshell-agents.apps.<cluster domain>`.
Mattermost's user is `alice` with the same password.

## Act 2: bob, opencode (container)

1. **Repository.** Publish `demo/devx-demo` as `sauagarwa/devx-demo`:

   ```bash
   cp -r demo/devx-demo /tmp/devx-demo && cd /tmp/devx-demo
   git init -b main && git add -A && git commit -m "Kudos Board baseline"
   git remote add origin https://github.com/sauagarwa/devx-demo.git
   git push -u origin main
   scripts/create-demo-issues.sh
   ```

   Protect `main` (pull request and the `ci` checks required).

2. **Token.** Create a fine-grained token for that repository only (Issues,
   Pull requests, Contents: read/write; Actions, Metadata: read) and store
   it for bob:

   ```bash
   # in values-secret.yaml (then ./pattern.sh make load-secrets):
   # - name: github
   #   vaultPrefixes: [hub/saw-bob]
   #   fields:
   #     - {name: api_key, value: <token>}
   #     - {name: provider, value: devx-demo-github}
   ```

3. **Image.** Build `images/saw-opencode` (the `build-opencode-image`
   workflow, or `podman build images/saw-opencode`) and pin it by digest.
   The `devx-demo-github` and `packages-readonly` profiles are published from
   `overrides/governance-profiles`, so no runtime image is built for them.

   ```yaml
   # overrides/saw-container-defaults.yaml
   containerDefaults:
     profileImageOverrides:
       demo-developer:
         coder: ghcr.io/<owner>/saw-opencode@sha256:<digest>
   ```

   An image built in-cluster (an OpenShift binary build in
   `saw-component-builds`) works too; let bob's namespace pull it:
   `oc policy add-role-to-group system:image-puller system:serviceaccounts:saw-bob -n saw-component-builds`.

4. **User.** Add bob to `overrides/saw-users.yaml`:

   ```yaml
   - name: bob
     ownerSubject: <make keycloak-user-info KC_USER=bob>
     profiles: [demo-developer]
     vaultPrefix: secret/data/hub
     customInferenceURL: https://<inference host>/v1
     values:
       deployment: {mode: container}
   ```

   The `custom-inference` provider needs `customInferenceURL` (its Secret
   carries the URL) even though the generic `coder` sandbox doesn't read it;
   `setup-opencode.sh` points opencode at the model.
   On a demo cluster, skip the operator boundary review by listing
   `overrides/saw-container-demo.yaml` after the defaults in the `saw-users`
   and `openshell-rhdh` `extraValueFiles` of a per-cluster values file
   (`values-cluster-<name>.yaml`; see `values-cluster-mxwk7.yaml`).

5. **Sandbox.** Container gateways have no Route, so connect the OpenShell
   CLI through a port-forward (once: map the gateway's certificate name to
   127.0.0.1, then configure the CLI):

   ```bash
   echo "127.0.0.1 bob-gateway.saw-bob.svc" | sudo tee -a /etc/hosts
   demo/devx-demo-sandbox/connect-gateway.sh bob
   oc port-forward -n saw-bob svc/bob-gateway 17670:17670   # keep running
   openshell gateway login                                  # sign in as bob
   ```

   Then, as bob:

   ```bash
   openshell sandbox exec -n coder -- env INFERENCE_URL=https://<inference host>/v1 \
     INFERENCE_MODEL=<model> bash -s < demo/devx-demo-sandbox/setup-opencode.sh
   openshell sandbox exec -n coder -- bash -s < demo/devx-demo-sandbox/boundary-check.sh
   openshell sandbox connect coder      # then: cd /sandbox/workspace/devx-demo && opencode
   ```

After each run, reset from your own machine:
`demo/devx-demo/scripts/reset-demo.sh --apply` (closes the agent's pull
requests, deletes its `feat/*` branches, reopens the feature issues).

## Contents

| Path | What |
|---|---|
| `charts/` | Mailpit, Mattermost, Radicale (digest-pinned) |
| `profiles/` | Their governance profiles (`CLUSTER_DOMAIN` placeholder) |
| `seed/` | `seed-demo.py` and `demo-data.json` (from the Red Hat One lab), `demo-sources.py` |
| `devx-demo/` | Initial content of `sauagarwa/devx-demo` |
| `devx-demo-reference/` | Both features implemented and tested (fallback) |
| `devx-demo-sandbox/` | `setup-opencode.sh`, `boundary-check.sh` |
