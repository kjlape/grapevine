---
status: planned
completed: ~
audited: 2026-11-01
wave: 3
---

# Slice 03 — Recover the tunnel and report live status

**Depends on:** 02-pair-configured-agent
**Parallel with:** none

**Done when:** Killing and restoring the receiver makes the running agent report disconnected, redial automatically with bounded backoff, and deliver a newly submitted webhook after recovery. `bin/grapevine status` reports that same process's connection state, uptime, delivered/failure counters and last-event metadata, without an inbound TCP listener, persisted payloads or internal delivery retries.

## Deliverables

### Lifecycle core — `lib/grapevine/lifecycle.rb`

Pure state transitions model connect/disconnect, bounded reconnect delay, heartbeat expiry, per-attempt outcome accounting and clean shutdown without converting failed requests into retries.

### Live agent integration — `lib/grapevine/agent.rb`, `lib/grapevine/receiver.rb`

Wire Action Cable heartbeat/control-frame monitoring, cleanup of pending attempts on disconnect, connection-generation isolation and automatic outbound redial/resubscription into the established runtime; consider the tunnel ready only after subscription confirmation. Reuse framework heartbeat behavior rather than adding a redundant server heartbeat protocol.

### Local status shell — `lib/grapevine/status.rb`, `lib/grapevine/cli.rb`

Expose owner-only Unix-socket snapshots to the status command, distinguish unavailable/stale process from disconnected tunnel and count completed downstream delivery outcomes without storing bodies or secrets.

### Operational contract — `docs/operations.md`

Document heartbeat/reconnect defaults, status lifetime/reset semantics, safe shutdown and the distinction between connection retry and prohibited webhook retry; status metadata is bounded and in-memory only.

### Verification — `test/grapevine/lifecycle_test.rb`, `test/acceptance/reconnect_status_test.rb`

Prove deterministic lifecycle decisions and real subprocess outage/recovery/status behavior.

## Tests

- Behavior/unit: injected clock/randomness yields bounded backoff, heartbeat expiry and correct counter/uptime transitions; late acknowledgements from an old connection cannot update a new attempt.
- Error path: drop a tunnel during delivery and verify bounded provider error, pending-attempt cleanup, no agent replay, no leaked status socket ownership and no secret/payload log output.
- CLI/acceptance: `bin/rails test test/grapevine/lifecycle_test.rb test/acceptance/reconnect_status_test.rb` passes; status observes connected, disconnected, then reconnected on the same agent process and newly submitted requests succeed.
- Integration: restart either side, simulate half-open tunnel and graceful shutdown; agent opens no inbound TCP port. Status counters describe outcomes since process start, not historical guarantees or provider identities inferred from payloads.

## Deployment

- **Order / rollout:** Upgrade receiver and agent together with documented matching protocol support; restart the agent to activate lifecycle/status behavior. Restrict the local Unix socket directory to its owner.
- **Data:** No migration or persisted event/counter history; counters and uptime reset on agent restart, and the socket is disposable runtime state.
- **Rollback:** Stop the agent, restore previous matching binaries/config and remove only the verified stale owner-owned socket; do not replay requests. Providers receive errors during downtime.
- **Post-deploy verification:** Observe live status during a controlled receiver restart, followed by automatic reconnection and successful delivery of a new request.
