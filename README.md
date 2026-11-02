# Grapevine

Grapevine is a project for passing webhooks from the public web into a secure environment such as a VPN or local network.

The problem: private networks are safer precisely because they aren't reachable from the public internet, but that same isolation makes it hard to connect local or private services to external services that rely on webhooks. Grapevine aims to bridge that gap while keeping a very small surface area, so that security remains easy to manage.

Think of it as the security guard for your private network: external webhook traffic enters through Grapevine, and Grapevine forwards it inward — to nothing more than it needs to.

## How it fits in

You use whatever is already available in your private networking setup. Ideally that includes something like an ACL (access control list), so that the public webhook receiver is granted access to only the one service it should reach — and nothing else on the network.

## Status

This project is aspirational. There is no code here yet.

**Update:** all four MVP slices (01–04, including recovery/status and
the recovery-safety review fixes) are code complete with acceptance
coverage; see `docs/setup.md`, `docs/transport.md` and
`docs/operations.md`. Slice 04 adds the deployment
and observation layer:

- `docs/deployment.md` — ordered operator runbook, proxy allowlist,
  secrets, rollback. **A real deployment has not been performed**; it
  is operator-owned and blocked on real DNS/TLS and credentials.
- `docs/evaluation.md` — the two-week real-provider evaluation record.
  **Not started**; no delivery evidence exists.
- `bin/grapevine-smoke` — smoke checks for a deployed topology
  (`--public` also verifies the deny-by-default proxy policy).
- `deploy/` — `compose.yml`, `Caddyfile`, `grapevine-agent.service`.
  The receiver runs exactly one Puma process; the agent is
  outbound-only and never listens inbound.
