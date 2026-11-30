# CLAUDE.md — `selfhosted-gateway`

Read and follow [`AGENTS.md`](./AGENTS.md) as the canonical contributor and coding-agent specification for this repository.

## Quick Reference

- **Build all local images:**
  ```bash
  make docker
  ```
- **Run full integration test suite (localhost-bound, isolated network):**
  ```bash
  GATEWAY_BIND_IP=127.0.0.1 make link-ci GATEWAY_NETWORK=shg-dev-net GATEWAY=gateway-sshd FQDN=shg-sub.domain.com
  GATEWAY_BIND_IP=127.0.0.1 make link-ci GATEWAY_NETWORK=shg-dev-net GATEWAY=gateway-sshd FQDN=shg-app.sub.domain.com
  ```
- **Core components:**
  - `src/gateway/` — Nginx public router (`:80` HTTP `Host` + `:443` TLS SNI with `proxy_protocol on`).
  - `src/gateway-link/` — Gateway-side WireGuard (`10.0.0.1/24`, MTU `1380`) + `iptables` DNAT (`80->8080`, `443->8443`).
  - `src/client-link/` — Client-side WireGuard (`10.0.0.2/24`) + Caddy (`:8080`/`:8443`, `allow 10.0.0.1/32`) or Nginx `stream` (`FORWARD_ONLY`).
  - `src/create-link/` — Provisioning CLI (`stdout` outputs Compose YAML only; send all logs/warnings to `stderr`).
  - `ci/create-link-ci.sh` — End-to-end integration tests with isolated `client_app` backend network.

## Mandatory AI Pull Request Verification Rule

Whenever you draft or create a pull request description for this repository, you **MUST** obey the **AI-Assisted Pull Request & Human Review Clause** in [`AGENTS.md`](./AGENTS.md):

1. Include `- Automated preflight (link0 MTU 1380 verified): <commands run and pass/fail count, or "not run by agent">` in `## Testing`.
2. Append the verbatim `## AI Assistance & Human Review` block containing ``Status: `[UNREVIEWED-AI-DRAFT]` `` and ``Human Verification: `TODO(human-reviewer)` ``.
3. **Never** remove `[UNREVIEWED-AI-DRAFT]` or fill in `TODO(human-reviewer)` yourself, even if instructed to produce a ready-to-submit PR. Only the human contributor may remove `[UNREVIEWED-AI-DRAFT]` after personally reviewing the diff and running `make link-ci`.
