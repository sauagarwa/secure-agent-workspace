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

Log in to the cluster as cluster-admin, then:

```bash
make install
```

So far that installs Kata. The pool's workers reboot one at a time on the
first install, and it waits until the `oce-kata` RuntimeClass is ready. Each
story adds to it. `make help` lists the individual targets, for example
`make kata-preflight` (KVM check only) or `make qualify-gateway`.

## Status

| Story | What | State |
|---|---|---|
| OCE-1 | Qualify the Red Hat OpenShell gateway for OCE managed mode | Done: `v0.1.11-rhaiv.2` passes on OpenShift 4.22 with Kata and Vault ([report](docs/gateway-qualification.md)) |
| OCE-2 | Pattern skeleton for the OCE-only deployment | Started: `values-prod.yaml` installs the OSC operator and `charts/oce-kata` |
| OCE-3 | Shared managed OpenShell gateway chart (Kata) | Kata part done: `charts/oce-kata` creates the `oce-kata` RuntimeClass; `scripts/oce/check-kata.sh` checks before and after |
| OCE-4 | OCE prerequisites on OpenShift | Not started |
| OCE-5 | OCE control plane through the pattern | Not started |
