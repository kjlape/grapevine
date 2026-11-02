---
status: planned
completed: ~
audited: 2026-11-01
wave: 4
---

# Slice 04 — Deploy the bridge and evaluate real deliveries

**Depends on:** 03-recover-and-report
**Parallel with:** none

**Done when:** A TLS public receiver and outbound-only private agent pass a deployed fault/isolation smoke test, two real providers deliver to the real configured internal destination, and an evaluation record reconciles their delivery IDs/outcomes across two weeks with zero events lost to tunnel drops beyond provider retry coverage—or explicitly records the pitch stop condition and halts expansion.

## Deliverables

### Runtime packaging — `Dockerfile`, `.dockerignore`, `config/puma.rb`

Adapt generated packaging for the proven locked runtime and one receiver process; retain scaffold without adding product accounts/UI and exclude secrets, payload fixtures and local status sockets from images.

### Deployment configuration — `deploy/compose.yml`, `deploy/Caddyfile`, `deploy/grapevine-agent.service`

Package public TLS/proxy routing, receiver static settings and private outbound-only agent supervision; expose only hook ingress and authenticated tunnel attachment, deny generated UI/auth/debug/profiler routes and avoid multi-process routing/brokers.

### Deployment verification — `bin/grapevine-smoke`, `test/grapevine/deployment_policy_test.rb`, `test/acceptance/deployment_smoke_test.rb`

Check endpoint isolation and actual deployed request/error/reconnect behavior without collecting webhook payloads or implementing a metrics endpoint.

### Operator handoff — `README.md`, `docs/deployment.md`, `docs/evaluation.md`

Provide ordered setup, rollback, network boundaries, secret handling, actual provider retry evidence and the two-week reconciliation checklist; record operator as evaluation owner, first-deployment date, due date and provider delivery IDs/outcomes without copied bodies or credentials. Operational evaluation notes are not a receiver event store.

## Tests

- Behavior/unit: deployment policy verifies single receiver process, TLS and static hooks, no secret baked into images, and deny-by-default public routing for generated account/UI/debug endpoints; permit the authenticated Action Cable mount with its tested agent origin policy. Verify no webhook envelope is sent to Solid Cable/database storage or an external broker, and production settings match the proven Wave 1 direct-channel configuration.
- Error path: disconnected tunnel and unreachable destination surface provider errors; wrong tunnel token is rejected; ambiguous acknowledgement does not trigger internal retries. A deliberately provider-retried request is deliverable after reconnect.
- CLI/acceptance: `bin/rails test test/grapevine/deployment_policy_test.rb test/acceptance/deployment_smoke_test.rb` passes in an isolated deployed topology; `bin/grapevine-smoke` against the real host confirms success, outage errors, recovery and rejected non-MVP endpoints.
- Integration: deliver from two real providers to the internal service using its own signature checks where supported; verify retry behavior from provider documentation/settings or controlled delivery attempts rather than assuming all providers retry automatically.
- Evaluation: reconcile provider delivery evidence with destination receipts at deployment and two weeks later; do not treat bridge counters alone as proof of zero loss. Record failure or inability to verify honestly; provider retry gaps invoke the no-queue stop condition.

## Deployment

- **Order / rollout:** Operator supplies host/DNS/TLS, credentials and internal destination; install locked runtime/image, prepare scaffold database and run generated migrations privately, configure static hook names/token and single-process receiver, apply proxy allowlist, then pair/start supervised private agent. Prove synthetic delivery before pointing the two providers at public URLs.
- **Data:** Generated template schema only; no webhook migration, backfill, persistence or replay. Existing scaffold data requires backup before template migrations; generated account routes remain externally denied.
- **Rollback:** Restore previous matching receiver/agent image and config, or disable provider URLs and stop both for first-release rollback. Preserve scaffold database backup; do not blindly reverse migrations with real scaffold data. In-flight requests fail to providers; there is no internal replay safety net.
- **Post-deploy verification:** `bin/grapevine-smoke` passes, local `bin/grapevine status` agrees with observed tunnel state, and both real providers have destination receipts. Operator evaluates again two weeks after first real deployment; ongoing babysitting or demonstrated retry-window loss stops scope expansion and triggers diagnosis/a separate bet.
