# Secure Agent Workspace on OpenClaw Enterprise

This branch (`oce`) is a separate version of the Secure Agent Workspace (SAW)
pattern in which [OpenClaw Enterprise](https://github.com/openclaw/openclaw-enterprise)
(OCE) provisions and manages agents. It deploys only OCE. It does not carry
SAW's VM, container or Kata workspace code from `main`, and it is not meant to
be merged back.

The platform around OCE comes from SAW:

- Kata-isolated OpenShell sandboxes behind one managed-mode OpenShell gateway
- Keycloak for sign-in
- Vault for credentials
- the governance interceptor in front of the gateway
- our own agent images

The branch is built up story by story. Code from `main` is brought over only
when a story needs it, and then only that piece.

## Install

There are two ways to install, over the same charts. Pick one per cluster.
Log in as cluster-admin first.

**GitOps (Argo CD).** Fork the repository, push the `oce` branch, then:

```bash
./pattern.sh make install   # checks KVM, then installs Argo CD and values-prod.yaml
make kata-verify            # waits for the Kata rollout
```

**Manual (no Argo CD).** Run the components' `-deploy` targets in order:

```bash
make kata-deploy            # OSC operator, charts/oce-kata, then waits for Kata
```

So far both install Kata: the plain workers reboot one at a time on the first
install, and the `oce-kata` RuntimeClass appears when they are done. Each
story adds to both paths. `make help` lists all targets.

Versions are pinned in one place, `overrides/values-oce.yaml`. Argo CD passes
it to every application and the scripts read their defaults from it.

## Status

| Story | What | State |
|---|---|---|
| OCE-1 | Qualify the Red Hat OpenShell gateway for OCE managed mode | Done: `v0.1.11-rhaiv.2` passes on OpenShift 4.22 with Kata and Vault ([report](docs/gateway-qualification.md)) |
| OCE-2 | Pattern skeleton for the OCE-only deployment | Done: `./pattern.sh make install`, the manual `make` path, pins in `overrides/values-oce.yaml`, CI render |
| OCE-3 | Shared managed OpenShell gateway chart (Kata) | Kata part done: `charts/oce-kata` creates the `oce-kata` RuntimeClass; `scripts/oce/check-kata.sh` checks before and after |
| OCE-4 | OCE prerequisites on OpenShift | Not started |
| OCE-5 | OCE control plane through the pattern | Not started |
