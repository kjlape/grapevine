# Grapevine deployment guide (operator handoff)

> **STATUS — BLOCKED / NOT PERFORMED.** No real deployment has taken
> place. Real DNS, TLS certificates, provider credentials and the
> internal destination are operator-supplied prerequisites; none were
> provisioned or authorized during this build. Everything below is the
> verified-as-far-as-possible configuration plus the ordered runbook the
> operator must execute. Do not treat this document as deployment
> evidence.

## What exists (locally verified)

- Single-process receiver packaging (`Dockerfile`, `config/puma.rb` pins
  `workers 0`; `WEB_CONCURRENCY` is deliberately ignored).
- Deny-by-default public proxy policy (`deploy/Caddyfile`): only
  `/hooks/*`, `/cable` and `/up` are public; the generated scaffold
  UI/auth/debug surface is denied with 404 at the proxy.
- Receiver topology (`deploy/compose.yml`): proxy holds the only
  published ports; the receiver has none; secrets come from an
  untracked `deploy/receiver.env`; scaffold data is volume-backed.
- Outbound-only agent supervision (`deploy/grapevine-agent.service`):
  no inbound listener, systemd restart, standard hardening.
- `bin/grapevine-smoke` — black-box smoke checks (see below), verified
  end to end by `test/acceptance/deployment_smoke_test.rb` against a
  locally booted topology. Proxy policy text is pinned by
  `test/grapevine/deployment_policy_test.rb`.

## Ordered setup

1. **Host / DNS / TLS** (operator): point a DNS name at the public host.
   Caddy obtains certificates automatically; edit the site address in
   `deploy/Caddyfile`.
2. **Secrets** (operator): create `deploy/receiver.env` (chmod 600,
   never committed — a policy test asserts it is absent from the repo):
   `RAILS_MASTER_KEY`, `GRAPEVINE_PAIR_TOKEN` (`openssl rand -hex 32`),
   `GRAPEVINE_HOOKS` (static comma-separated names),
   `GRAPEVINE_ALLOWED_ORIGINS=https://<your-host>`.
3. **Build and start the receiver**: `docker compose -f deploy/compose.yml
   up -d --build receiver caddy`. One receiver process only — never scale
   it (the in-process attachment registry requires a single process).
4. **Back up scaffold data**: `deploy/data/` holds the template's cache/
   queue SQLite databases. Back it up before any template migration; do
   not blindly reverse migrations with real scaffold data.
5. **Install the agent on the private host**: deploy the repo, copy
   `grapevine.example.toml` → `/etc/grapevine/grapevine.toml` (chmod 600,
   receiver-wide token, one fixed `forward_to` per hook), install
   `deploy/grapevine-agent.service`, `systemctl enable --now
   grapevine-agent`.
6. **Pair first** (before any provider traffic): `bin/grapevine pair
   --receiver <your-host>` must print one public URL per hook. Token is
   shared out of band only — never over the public endpoint, never in a
   repo or image.
7. **Synthetic delivery before providers**: run the smoke tool (below)
   and confirm `bin/grapevine status` agrees with the observed tunnel
   state. Only then point providers at `https://<host>/hooks/<name>`.

## Smoke checks

```sh
bin/grapevine-smoke --receiver https://<host> --hook <hook> --public
```

- `provisioned_hook_delivery` — one synthetic (nonce-based) payload must
  reach the internal destination and return its status. No payload is
  stored or printed.
- `unknown_hook_is_404` — unprovisioned hook names stay 404.
- `--public` adds deny checks: `/`, `/sign_in`, `/sign_up` must be
  proxy-denied (403/404); `/up` must be 200.
- While the agent is stopped, re-run with `--expect-tunnel-down`:
  the receiver must surface 503, never a fabricated success.

## Network boundaries

- Public → public host: only 80/443 on the proxy.
- Proxy → receiver: private compose network only; receiver has no
  published ports.
- Agent → receiver: one outbound WebSocket (`/cable`, authenticated by
  the shared token and origin policy).
- Agent → destination: outbound HTTP(S) to the fixed URLs in the agent's
  own config. The receiver never learns internal URLs. The network ACL
  around the destination remains the real boundary.

## Secret handling

- `GRAPEVINE_PAIR_TOKEN` is receiver-wide: rotation changes the receiver
  env and every agent config at the same time; mismatched windows reject
  connections and providers see errors (their retries apply).
- **Token appears in the tunnel URL query string.** The agent
  authenticates `/cable` with `?token=…&hooks=…` (`Agent#build_ws_url`).
  Anything that observes that request in plaintext — notably a
  TLS-terminating proxy such as the bundled Caddy — can see it.
  Mitigations, in order of reliance: the packaged `deploy/Caddyfile`
  enables **no access logging** (no `log` directive), so the token is
  not written to proxy logs by default; if you enable access logging,
  redact query strings (Caddy `log` with the `query` field deleted) or
  treat the log destination as secret-bearing; rotate the receiver-wide
  token with the documented rotation procedure if exposure is
  suspected. No claim is made that the token is hidden from the
  TLS-terminating proxy itself.
- Tokens never appear in images (`.dockerignore` excludes
  `grapevine.toml`, `deploy/`; policy tests enforce this), logs, or this
  documentation.

## Rollback

- First release: disable the provider webhook URLs and stop both the
  receiver (`docker compose ... down`) and the agent
  (`systemctl stop grapevine-agent`). Restore the scaffold data backup if
  needed.
- Later releases: redeploy the previous matching image/config. In-flight
  requests fail to providers; there is **no internal replay safety
  net**.

## Blocked / not performed

- No host, DNS name, TLS certificate, or provider credential was
  provisioned.
- No `bin/grapevine-smoke` run against a real public host has occurred.
- The two-week evaluation in `docs/evaluation.md` has not started; it
  begins only after a real first deployment.
