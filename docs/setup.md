# Grapevine agent setup

Two programs and one config file: a public **receiver** (Rails, slice 01)
and a private **agent** that dials out and forwards webhooks verbatim to
one fixed local destination per hook.

## 1. Provision the receiver (public host, operator)

The receiver owns a static allowlist — there is no registration endpoint
and no dynamic routing API:

```sh
export GRAPEVINE_PAIR_TOKEN="$(openssl rand -hex 32)"   # receiver-wide secret
export GRAPEVINE_HOOKS="gh-ci,stripe-billing"           # static hook names
bin/rails server                                        # behind your TLS proxy
```

The token is shared with the agent operator **out of band** (password
manager, SSH copy) — never over the public endpoint, never in a repo.

## 2. Write the agent config (private network)

Copy `grapevine.example.toml` to `grapevine.toml` next to the agent (or
anywhere — pass `--config PATH`). Fill in the receiver host, the shared
token, and one fixed local destination per hook. Then lock it down:

```sh
chmod 600 grapevine.toml   # owner-only; the CLI warns on looser modes
```

Rules the config enforces *before any networking*:

- `receiver` — bare hostname (optionally `http(s)://` and port for local dev).
- every hook needs `token` and `forward_to` (an absolute `http(s)` URL);
  unknown settings are rejected.
- the token is **receiver-wide**: all hook blocks must carry the same
  value — conflicting tokens are rejected.
- hook names: letters, digits, `_`, `.`, `-`.

## 3. Pair

```sh
$ bin/grapevine pair --receiver grapevine.example.com
✓ Agent paired. Public URL: https://grapevine.example.com/hooks/gh-ci
✓ Agent paired. Public URL: https://grapevine.example.com/hooks/stripe-billing
```

Pairing authenticates with the shared secret and verifies every
configured hook can attach on the receiver, then disconnects. It never
creates accounts and never registers or mutates receiver routes — an
unprovisioned hook name simply fails pairing. Failure modes exit
nonzero with an actionable message and **never echo the token**: wrong
secret, unreachable receiver, unprovisioned hook, or the hook already
attached by another running agent (pairing does not evict it).

## 4. Start

```sh
$ bin/grapevine start
listening for webhooks → http://ci.internal:8080/github-events (hooks/gh-ci)
listening for webhooks → http://billing.internal:9000/stripe (hooks/stripe-billing)
```

All configured hooks ride **one** outbound connection; each hook routes
only to its own fixed destination from the config. Nothing on the wire
can change a destination — the receiver never learns your internal URLs.
Stop with `TERM`/`INT` (Ctrl-C).

## Rotation

The token is shared, so rotation changes the receiver
(`GRAPEVINE_PAIR_TOKEN`) and **every** token reference in agent configs
at the same time. While mismatched, connections are rejected and
providers receive errors (their own retries apply). Destination URLs are
agent-local and unaffected.

## Security posture

- Anyone with the config can connect an agent; the network ACL around
  the destination remains the real boundary (see README).
- Keep `grapevine.toml` owner-only and out of repos (`grapevine.toml` is
  git-ignored by default). Secrets are never logged or printed by the CLI.
- The internal destination receives traffic from anyone who knows the
  public URL; destination-side signature verification (which passes
  through verbatim) is how it authenticates providers.
