---
status: planned
completed: ~
audited: 2026-11-01
wave: 1
---

# Slice 01 — Forward a webhook through an authenticated tunnel

**Depends on:** none
**Parallel with:** none

**Done when:** A real Puma receiver accepts an opaque webhook, sends it over a single agent-initiated authenticated Action Cable connection, and returns the internal HTTP destination's result; binary bodies and signing headers survive, and disconnected/failed delivery returns a bounded error, never a false success. The unchanged Rails Quest scaffold boots and the locked runtime passes the acceptance test.

## Deliverables

### Application scaffold — `Gemfile`, `Gemfile.lock`, `.ruby-version`, `config/application.rb`, `config/database.yml`, `db/schema.rb`, `app/`, `bin/rails`

Generate Rails using the unchanged Rails Quest template pinned in the overview; retain generated UI/authentication artifacts without adding MVP behavior to them, resolve dependencies, and retain template migrations. These are scaffold outputs, not pre-existing files; preserve repository docs when importing the generated application.

### Transport model — `lib/grapevine/protocol.rb`

Functional core defines opaque request/response envelopes, correlation, allowed framing/header rules and bounded request validation without payload interpretation.

### Receiver coordination — `lib/grapevine/receiver.rb`, `config/puma.rb`

Coordinate one active agent attachment, bounded in-flight attempts/deadlines and synchronized request completion in a single process; reject saturation and absent agents rather than queueing, and keep acknowledgement processing independent of waiting ingress threads.

### Rails ingress and Cable shell — `app/controllers/hooks_controller.rb`, `app/channels/application_cable/connection.rb`, `app/channels/tunnel_channel.rb`, `config/routes.rb`, `config/cable.yml`, `config/initializers/grapevine.rb`

Expose raw-body static hook ingress independently of scaffold session authentication, authenticate Cable connections with the receiver-wide secret, authorize only static hook attachments and return correlated destination acknowledgements; transmit directly to the attached channel without storing payloads in Solid Cable or another adapter. Configure and verify origin policy for the non-browser agent without weakening secret authentication.

### Agent shell — `lib/grapevine/agent.rb`, `lib/grapevine/forwarder.rb`, `bin/grapevine`

Provide development launch inputs and a real outbound Ruby Action Cable protocol consumer forwarding only to an operator-supplied local destination; select and lock its WebSocket client dependency, handle Cable negotiation/subscription/control frames and verify TLS. Return downstream outcomes with no retries, no redirects to unconfigured destinations, no payload logging and no payload files. No custom WebSocket server or EventMachine dependency is prescribed.

### Runtime contract — `docs/transport.md`

Document shared-secret/static-hook configuration, limits and development invocation; define method/query/body and end-to-end header preservation, unavoidable Host/hop-by-hop/framing exceptions, destination non-success behavior and at-least-possible duplicate delivery after ambiguous failures. Receiving HTTP bytes in memory must not spill request bodies to payload tempfiles.

### Verification — `test/grapevine/protocol_test.rb`, `test/grapevine/bridge_test.rb`, `test/acceptance/tunnel_delivery_test.rb`

Prove the transport outcome and compatibility with locked Rails/Action Cable/Puma and Ruby client versions rather than mocks alone; include connection/channel authorization and wire-protocol behavior.

## Tests

- Behavior/unit: protocol round trips binary bodies and signing headers, handles query/method and repeated end-to-end header values according to the documented Rack limitations; never parses JSON payload content.
- Behavior/unit: correlated responses complete only the matching attempt; unknown hooks, invalid tokens, excess body size and concurrency limits reject predictably.
- Error path: no agent, failed destination connection, non-success downstream response and expired attempts cannot become provider success; late responses cannot complete a different attempt.
- CLI/acceptance: `bin/rails test test/grapevine/protocol_test.rb test/grapevine/bridge_test.rb test/acceptance/tunnel_delivery_test.rb` passes; the acceptance test launches real receiver, agent and recording destination and verifies exact body/signature inputs and response propagation.
- Integration: concurrent attempts do not exhaust the threads needed for Cable acknowledgements; missing agent and destination timeouts complete within documented bounds; destination redirects are not followed; no payload disk artifacts or adapter records appear. Prove opaque binary round trips through JSON-safe envelopes, subscription confirmation before readiness, rejected subscription handling, origin policy and TLS certificate validation.
- Error path: a successful channel transmission is never treated as a destination acknowledgement; disconnect/unsubscribe clears attachment and fails pending requests, and stale-connection responses cannot complete new attempts. Verify selected production configuration works without external broker or persistent payload adapter; do not assume the development async adapter is production-supported.

## Deployment

- **Order / rollout:** Development-only first; install and lock Rails/template dependencies, run generated migrations, launch receiver with static hook names/shared secret and single-process Puma, then agent. No public exposure in this slice.
- **Data:** Only generated template schema is migrated; no webhook tables, queue, persisted payloads or replay. Validate generated migration success with `bin/rails db:migrate:status`.
- **Rollback:** Stop development processes and revert scaffold/runtime changes; discard only disposable development databases. Never overwrite an operator database or existing repository docs.
- **Post-deploy verification:** The acceptance command above proves real loopback delivery; dependency incompatibility blocks Wave 2 and returns for a feasibility decision.
