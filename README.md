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

## Status

| Story | What | State |
|---|---|---|
| OCE-1 | Qualify the Red Hat OpenShell gateway for OCE managed mode | In progress: [docs/gateway-qualification.md](docs/gateway-qualification.md) |
| OCE-2 | Pattern skeleton for the OCE-only deployment | Not started |
| OCE-3 | Shared managed OpenShell gateway chart (Kata) | Not started |
| OCE-4 | OCE prerequisites on OpenShift | Not started |
| OCE-5 | OCE control plane through the pattern | Not started |
