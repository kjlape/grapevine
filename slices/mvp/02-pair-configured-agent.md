---
status: planned
completed: ~
audited: 2026-11-01
wave: 2
---

# Slice 02 — Pair and start a configured agent

**Depends on:** 01-forward-through-tunnel
**Parallel with:** none

**Done when:** Given a valid `grapevine.toml` and a receiver with a static allowed hook, `bin/grapevine pair --receiver HOST` authenticates and prints the stable public hook URL, and `bin/grapevine start` delivers a real webhook only to the configured destination without additional launch arguments. Invalid configuration or failed pairing exits nonzero without leaking secrets or mutating receiver routes.

## Deliverables

### Configuration core — `lib/grapevine/config.rb`, `Gemfile`, `Gemfile.lock`

Add and lock a verified TOML parser, validate receiver/hook/token/destination values and prevent configuration from authorizing arbitrary remote-selected destinations; token is receiver-wide despite its placement in each hook block, so conflicting tokens are invalid.

### CLI orchestration — `bin/grapevine`, `lib/grapevine/cli.rb`

Replace development launch inputs with documented pair/start commands, explicit config path selection, actionable exit errors and authenticated pairing validation over the existing tunnel; pairing neither creates accounts nor dynamically registers hooks on the receiver.

### Operator example — `grapevine.example.toml`, `docs/setup.md`

Describe owner-only secret file permissions, receiver-side static hook provisioning, shared-secret rotation and the one outbound connection mapping configured hooks to fixed local destinations; secrets are provisioned out of band, not minted by a public registration endpoint.

### Verification — `test/grapevine/config_test.rb`, `test/acceptance/pair_start_test.rb`

Cover parsing/security boundaries and a complete pair-to-delivery command-line flow using the transport from slice 01.

## Tests

- Behavior/unit: valid pitch-shaped TOML parses; missing settings, malformed URLs, unsupported schemes, invalid hook names and conflicting receiver-wide tokens fail before networking.
- Error path: wrong secret, unavailable receiver or unprovisioned hook causes nonzero pair exit without printing tokens; a receiver message cannot change the destination.
- CLI/acceptance: `bin/rails test test/grapevine/config_test.rb test/acceptance/pair_start_test.rb` passes; pair prints `https://HOST/hooks/HOOK`, then start forwards a request to the configured local server.
- Integration: multiple configured hooks use one authenticated outbound connection and route only to their corresponding destinations; the receiver retains no internal destination URLs. Pair validation does not evict a running agent silently; simultaneous attachment behavior is explicit and tested.

## Deployment

- **Order / rollout:** Provision static receiver hook names and shared token first; create owner-readable TOML inside the private network, run pair, then start. No dynamic receiver routing API is introduced.
- **Data:** Configuration only; no payload/schema migration. Example values are placeholders, never real credentials.
- **Rollback:** Stop configured agent and restore previous executable/config together. Rotation requires receiver and all configured token references to be changed together; disconnected attempts error to providers.
- **Post-deploy verification:** Pair succeeds and configured acceptance delivery reaches exactly the selected recording destination; invalid token is rejected.
