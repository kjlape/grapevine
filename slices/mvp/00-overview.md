---
status: planned
pitch: pitches/mvp.md
cycle_started: ~
cycle_completed: ~
audited: 2026-11-01
---

# Grapevine MVP Slice Overview

**Context:** This is a greenfield build, not an extension of an existing Rails application: `README.md:13-15` explicitly says there is no code. Repository inventory found no manifests, lockfiles, application directories, schema, or tests. The product bridges public webhooks into a private network (`README.md:3-5`) with destination isolation (`README.md:11`). All implementation paths below are proposed new files, not discovered modules.

**Scope:** Build the Rails receiver and Ruby dial-out CLI, one destination per configured hook, synchronous delivery outcomes, reconnect, and local status. Do not add payload persistence, internal delivery retries, signature checks, fan-out, dashboards, or product account features.

**Approved scaffold exception:** On 2026-11-01 the operator explicitly selected Rails Quest unchanged and directed us to ignore its generated UI for now. Keep its generated authentication, UI, and schema as dormant scaffold; do not extend them for MVP functionality. Only hook ingress and authenticated tunnel pairing are exposed by the production proxy allowlist. This exception does not authorize future account/UI work in this cycle. Bet approval was explicit and the reviewed pitch digest matched before lifecycle updates; no review bypass was used.

## Prerequisites

| Prerequisite | Why it is needed | Delivered by | Status |
|---|---|---|---|
| Ruby and Bundler; Rails 8 compatible version pinned in `.ruby-version`, `Gemfile`, `Gemfile.lock` | Reproducible runtime and unchanged template execution | `01-forward-through-tunnel` | Ruby 3.4.10 observed locally; Rails shim has no active version; install and compatibility probe required |
| Rails Quest `default.rb` at commit `5a82ed3ea0d45d75eeb453abbc4217fb9b8ef075` | Requested application scaffold | `01-forward-through-tunnel` | Upstream HEAD verified with git; template inspected, not executed |
| Template gems: standard, rails_best_practices, rails-erd, authentication-zero, css-zero, rack-mini-profiler, flamegraph, stackprof, memory_profiler; their transitive dependencies | Unmodified template installs these and generates authentication/UI | `01-forward-through-tunnel` | Declared in upstream `default.rb:1-25`; exact resolutions unverified until lockfile generation |
| Rails default SQLite/schema, including generated account tables | Template runs migrations; no webhook storage | `01-forward-through-tunnel` | Planned; no existing schema. Rails 8 avoids template's pre-8 litestack branch |
| Puma and Rails Action Cable; Ruby WebSocket client selected and locked in slice 01 | Rails-native authenticated tunnel and outbound Action Cable protocol consumer | `01-forward-through-tunnel` | Rails guide documents connection authentication, channels and Puma support; Ruby client protocol/TLS compatibility must be verified in Wave 1. No Faye server or EventMachine requirement |
| Action Cable transport configuration in `config/cable.yml` and `config/initializers/grapevine.rb` | Direct channel delivery with no payload persistence or external broker | `01-forward-through-tunnel` | Planned: direct channel transmission and in-process attachment registry. Do not send webhook envelopes through Solid Cable or another persistent adapter. Prove selected-version adapter behavior; async is documented as development/test-only, not an assumed production solution |
| TOML parser (`toml-rb`, locked after compatibility check) and `grapevine.toml` | Pitch's receiver, token, hook and destination settings | `02-pair-configured-agent` | Assumption: parser compatibility; settle with fixture parse and lockfile in slice 02 |
| `GRAPEVINE_PAIR_TOKEN`, `GRAPEVINE_HOOKS`, `GRAPEVINE_DELIVERY_TIMEOUT`, `GRAPEVINE_MAX_BODY_BYTES`, `GRAPEVINE_MAX_INFLIGHT` | Operator-owned static hook allowlist, shared receiver secret, bounded in-memory attempts | `01-forward-through-tunnel` | Planned; concrete defaults selected and tested there; secret never embedded in docs |
| Local owner-only status socket and reconnect/heartbeat defaults | Read running agent state without inbound network listener | `03-recover-and-report` | Planned; operational defaults documented in that slice |
| Public DNS/TLS host, proxy WebSocket support, internal destination and two provider credentials | Real production outcome | `04-deploy-and-observe` | Operator-supplied; availability and provider retry behavior unverified |

## Dependency Graph

```text
01-forward-through-tunnel
  └── 02-pair-configured-agent
        └── 03-recover-and-report
              └── 04-deploy-and-observe
```

## Parallelism Opportunities

### Wave 1 — Prove a delivery (sequential)
- **01** Generate the requested scaffold and prove an authenticated loopback delivery with real sockets, including errors and byte fidelity.

### Wave 2 — Make setup usable (sequential after Wave 1)
- **02** Replace development CLI inputs with validated TOML and usable pair/start commands; receiver registration remains static.

### Wave 3 — Survive interruption (sequential after Wave 2)
- **03** Add automated reconnect and truthful local status for the running agent.

### Wave 4 — Operate the bridge (sequential after Wave 3)
- **04** Deploy through TLS with explicit route isolation, fault smoke tests, and a two-week provider evaluation.

No independent parallel stream is claimed: setup, lifecycle, and rollout share the same runtime contract. Parallel coding here would hide dependencies rather than shorten the cycle.

## Slice Audit

| Slice | Minimal | Sufficient | Notes |
|---|---|---|---|
| `01-forward-through-tunnel` | Scaffold, protocol, shell and tests all support one real delivered request | Yes, including receiver/agent launchers and runtime probe | Merged bootstrap and transport layers into one vertical delivery; highest size risk, limit to a single development hook |
| `02-pair-configured-agent` | Only configuration, pairing and configured launch | Yes, extends 01 without rebuilding transport | Pair is authenticated attachment validation, not dynamic receiver configuration or user registration |
| `03-recover-and-report` | Recovery and status both describe one live agent lifecycle | Yes, depends on configured launch from 02 | Combined small status work with reconnect; no metrics service or event history |
| `04-deploy-and-observe` | Packaging, isolation and real-provider checks support safe launch and outcome | Yes, uses all prior CLI/runtime behavior | No new transport implementation; two-week observation is calendar time, not two weeks of development |

**Verdict:** Four minimal, dependency-complete vertical slices; avoid a schema-only/bootstrap-only slice, speculative abstractions and parallel streams. Wave 1's compatibility probe is a prerequisite to further work, not a claim that the runtime is already verified. Each slice targets a few hours; stop and revisit the graph if template compatibility consumes that budget.

## Risks & Checkpoints

| Risk | Affects | Mitigation | Checkpoint |
|---|---|---|---|
| Unexecuted template and unpinned dependency compatibility | 01 onward | Generate in scratch directory with unchanged pinned template, lock dependencies; preserve existing pitch/docs when importing | Real Puma/agent acceptance test passes before later waves |
| Request threads exhaust resources needed for Action Cable acknowledgements, or multiple Puma workers split registry | 01, 03, 04 | One receiver process, bounded attempts, separate Cable worker capacity and thread-safe direct channel attachment; no external broker or persistent payload adapter | Concurrent delivery plus deadline/disconnect tests pass without hang; locked production configuration demonstrates no payload persistence |
| Literal HTTP wire fidelity is impossible across proxies | 01, 04 | Preserve method, opaque body bytes and end-to-end headers; document Host/framing/hop-by-hop exceptions, preserve signing inputs and query; reject unsupported cases explicitly | Binary/HMAC and repeated-header acceptance cases pass; never parse payloads |
| Agent-selected routing would violate dumb receiver constraint | 01, 02 | Receiver owns static allowed hook names; agent supplies neither destination URLs nor new receiver routes | Unknown hook cannot register or deliver |
| Generated auth/UI and profiler expose unrelated surface | 01, 04 | Keep unchanged scaffold but production proxy allowlists only webhook/tunnel endpoints; disable production debug profiling | External account/root/debug probes are rejected |
| Provider retries may not cover outages | 04 | Verify each selected provider's actual behavior; never promise automatic retries without evidence | Two-week reconciliation and pitch stop condition |
| Timeout after destination committed can cause duplicates | 01, 03, 04 | No exactly-once promise, no internal retries, destination handles duplicates | Inject lost acknowledgement and observe provider error without internal replay |
| External prerequisites unavailable | 04 | Operator supplies DNS/host/destination/providers; no silent substitute for real evaluation | Deployment readiness checklist signed off |

### Wave checkpoints

- [ ] After Wave 1: `bin/rails test test/grapevine/protocol_test.rb test/grapevine/bridge_test.rb test/acceptance/tunnel_delivery_test.rb` passes on locked dependencies with real socket forwarding.
- [ ] After Wave 2: `bin/rails test test/grapevine/config_test.rb test/acceptance/pair_start_test.rb` passes; pair prints a stable URL and start uses only configured destinations.
- [ ] After Wave 3: `bin/rails test test/grapevine/lifecycle_test.rb test/acceptance/reconnect_status_test.rb` passes; no internal retry or inbound agent TCP listener.
- [ ] After Wave 4: `bin/grapevine-smoke` against the deployed topology passes including rejected non-MVP routes.
- [ ] Final, two weeks after first deployment: real webhooks from at least two providers delivered to a real internal service with zero events lost to tunnel drops that provider retries did not cover; otherwise invoke pitch stop conditions rather than adding a queue.

## Architecture Conventions

There is no existing functional-core/imperative-shell convention to extend (`README.md:15`, repository inventory). Introduce pure envelope/config/header rules in `lib/grapevine/`; keep ingress coordination, timers, Net::HTTP delivery and local status IPC in named shell components there. `app/controllers/hooks_controller.rb` handles raw webhook ingress independently of generated session authentication/CSRF requirements. `app/channels/application_cable/connection.rb` authenticates the receiver-wide agent secret independently of generated user accounts; `app/channels/tunnel_channel.rb` manages authenticated attachment and acknowledgements. `config/routes.rb` mounts ingress and Cable; `config/puma.rb` fixes the single-process assumption. `bin/grapevine` is a Ruby CLI consumer of the Action Cable wire protocol, not a browser client or a second Cable server. Direct channel transmission avoids pub/sub payload storage; successful transmission is not successful delivery. Scaffold schema is not a webhook store. Tests use Rails' generated runner with behavior/channel tests in `test/grapevine/` and subprocess/socket acceptance in `test/acceptance/`.

## Feasibility evidence and assumptions

- Local inspection on 2026-11-01: `git ls-files`, filesystem inventory and `README.md:13-15` establish no existing app, manifest, tests or schema. Ruby reports 3.4.10; `rails --version` fails due to unset mise shim. No libraries were installed during slicing.
- [Rails Quest README](https://github.com/RailsQuest/rails-templates) documents Rails defaults and the template invocation. [Pinned template source](https://github.com/RailsQuest/rails-templates/blob/5a82ed3ea0d45d75eeb453abbc4217fb9b8ef075/default.rb): lines 1-25 declare dependencies, lines 27-29 select pre-8 litestack, lines 31-45 generate UI/auth and migrate. This is upstream evidence, not a local application already present.
- [Rails Action Cable guide](https://guides.rubyonrails.org/action_cable_overview.html), sections 3, 5, 7–10, documents connection authentication, channel subscription/actions, ephemeral broadcasts, worker pools, origin configuration and Puma support. Its supplied consumer is JavaScript, not proof of a Ruby client's compatibility. Slice 01 must select and lock a Ruby WebSocket client and verify Cable subprotocol negotiation, welcome/confirmation/rejection/ping handling, outbound actions and TLS validation against the actual server. Encode opaque body bytes losslessly inside Cable's JSON envelopes without interpreting payload content.
- The guide warns that async is development/test-only and describes Solid Cable as database-backed. Do not assume Rails defaults satisfy the no-storage contract. Wave 1 must verify direct channel delivery without payload broadcasts, a non-persisting production configuration and concurrent acknowledgement handling. AnyCable is deferred unless a concrete failed probe justifies a separate decision; it is not a planned service. If the probe cannot satisfy the constraints, stop for a feasibility decision rather than silently adding Redis, persistence or an alternative server.
- TOML parser, exact Rails release, template-generated routes/schema and native-extension support are explicitly unverified prerequisites. Slice 01 locks a working Rails/template/runtime combination; slice 02 verifies the parser. Exact implementation signatures and test harness internals belong to slice-planner.
