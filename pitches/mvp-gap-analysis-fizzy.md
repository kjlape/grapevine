# Gap Analysis: Fizzy Agent Use-Case vs. Grapevine MVP

**Date:** 2026-10-30
**Against:** `pitches/mvp.md` (status: pitched)
**Motivating use-case:** replace a Fizzy polling daemon with an event-driven agent that reacts to Fizzy webhook events.

---

## 1. The use-case, stated precisely

Today: an agent polls the Fizzy API (ETag-based polling is available) to detect card events (`card_published`, `card_assigned`, `card_closed`, etc.) and reacts.

Target: Fizzy pushes webhook events; the agent inside the private network receives them and reacts. No polling.

Facts about Fizzy's webhook system (from `help.fizzy.do` and `basecamp/fizzy` API docs):

- Webhooks are **per-board**, admin-only to manage.
- You subscribe to a chosen list of `subscribed_actions` (11 card/comment actions today).
- Payload URL is a single HTTPS endpoint; **immutable after creation**.
- Fizzy signs deliveries: a `signing_secret` is returned once at creation, with `X-Webhook-Signature` and `X-Webhook-Timestamp` headers.
- Fizzy tracks **delivery history** (`deliveries` endpoint) with state and response codes; webhooks can be deactivated (implying Fizzy disables them after repeated failures) and manually reactivated.
- Payload format is Fizzy's own JSON event envelope (`event.id`, `action`, `eventable`, etc.), not a generic relay.

## 2. Verdict up front

**The MVP covers the transport gap fully — that is its job, and Fizzy fits it.** The gaps are almost all in the *agent-side* of the use-case, which the MVP pitch deliberately scopes out. None are fatal to the MVP bet; two are real design decisions that must be made before this use-case can be the first deployment.

## 3. What the MVP covers (no gap)

| Need | MVP provision |
|---|---|
| Public URL reachable from Fizzy (SaaS, can't call into a private network) | `https://grapevine.example.com/hooks/<name>` |
| No inbound ports into the private network | Agent dials out; single outbound tunnel |
| Events reach the agent's process | Verbatim forward to one internal destination |
| One provider type per hook | One `hooks.fizzy` entry → `http://agent.internal/...` |
| Observability of "is it working" | `grapevine status` + logs |
| Setup effort | `pair` + `start` — smaller than the polling daemon it replaces |

The architecture maps cleanly: Fizzy → receiver → tunnel → agent → your event-handler endpoint. No No-Go is violated by this use-case.

## 4. Gaps

### Gap 1 — Retry semantics: Fizzy is not GitHub (HIGH — the stop-condition tripwire)

The MVP's entire delivery guarantee rests on **provider retries**. That assumption was checked against GitHub, not Fizzy. Fizzy's docs show a *delivery log* with per-delivery state, and webhooks that get **deactivated** after failures — which suggests Fizzy retries some bounded number of times and then turns the webhook off entirely.

Consequences:

- A tunnel outage longer than Fizzy's retry window loses events **and may silently deactivate the webhook**, so loss continues after the tunnel recovers.
- If the webhook deactivates, only a human (admin) reactivating it restores flow. "Nothing to manage" fails quietly.

**Action:** this is exactly the MVP's declared stop condition, but it will likely be hit by the *first* deployment if Fizzy is provider #1. Recommend: (a) empirically determine Fizzy's retry count/window and deactivation policy before relying on it, (b) treat Fizzy as a stress case, and keep GitHub (or another generous retrier) as provider #2 for the success criteria, (c) pre-decide the tripwire response — e.g., the agent alerting on gap detection, or a later "replay/backfill" pitch using the Fizzy deliveries endpoint as the replay source.

### Gap 2 — No event-loss detection at the agent (HIGH for an *agent* use-case)

A polling daemon naturally recovers missed events (the next poll sees current state). An event-driven agent that reacts and *forgets* has no such safety net — and the MVP explicitly has no sequence numbers, no queue, no replay. Grapevine forwards verbatim and drops held-but-undeliverable events by design.

For a kanban automation, a missed `card_assigned` may mean a task an AI agent was supposed to pick up simply never runs, with no signal anywhere.

**Action:** the reacting agent (not Grapevine) needs a compensating mechanism — e.g., periodic lightweight reconciliation poll (a much slower polling loop, or one triggered by Grapevine `status`/disconnect events). The MVP doesn't block this; just don't retire the polling code entirely.

### Gap 3 — Signature verification is a No-Go, but Fizzy hands you the material (MEDIUM)

The MVP's security posture: the destination is open to anyone who knows the public URL; destination-side verification is the answer. Fizzy is unusually well-suited: it provides a `signing_secret`, `X-Webhook-Signature`, and `X-Webhook-Timestamp` — a straightforward HMAC check with timestamp tolerance.

But the *reacting agent* must implement this itself; Grapevine deliberately won't. Since the agent is code you're writing anyway for this use-case, this is a task, not a gap in Grapevine — but it should be an explicit acceptance criterion for the agent, because the MVP's posture makes your Fizzy endpoint effectively public-knowledge-equivalent.

### Gap 4 — Fizzy URL immutability vs. Grapevine URL stability (LOW)

Fizzy's `payload_url` is immutable after webhook creation. If the Grapevine public host or hook name ever changes, you must **delete and recreate** each board's webhook and re-store new `signing_secret`s. Minor operational friction; worth noting in setup docs so hook names are chosen to be permanent.

### Gap 5 — Per-board webhooks multiply config (LOW)

Fizzy webhooks are per-board. N boards → N Fizzy webhooks. Grapevine's model is one hook → one destination, so all boards can share a single Grapevine hook/URL and the *agent* can fan boards out by parsing the event envelope (board id is in the payload). No Grapevine change needed — but the event-filtering the MVP refuses to build now lives in the destination agent. Confirm the agent is prepared to filter board/action types itself.

### Gap 6 — Success criteria vs. first deployment (PROCESS)

The MVP's success signal requires **two providers**. If Fizzy is the motivating deployment, it is likely to also be the riskiest (Gap 1). Ordering matters: deploy Fizzy *plus* a well-behaved retrier (GitHub) so the two-week evaluation tests the tunnel, not Fizzy's retry generosity. Otherwise a Fizzy-native gap could fail the MVP even though the MVP works for normal providers.

## 5. Summary table

| # | Gap | Severity | Owner | MVP change needed? |
|---|---|---|---|---|
| 1 | Fizzy retry window unknown; auto-deactivation risk | High | Pre-deployment research + stop-condition plan | No — it *is* the stop condition |
| 2 | No loss detection / recovery for an event-driven agent | High | Reacting agent (reconciliation poll) | No |
| 3 | Signature verification must live in the agent | Medium | Reacting agent | No (deliberate No-Go) |
| 4 | Immutable payload_url on any Grapevine endpoint change | Low | Ops docs | No |
| 5 | Per-board webhooks; filtering moves into agent | Low | Reacting agent | No |
| 6 | Success criteria need a second, generous-retry provider | Process | Deployment plan | No |

## 6. Recommendation

Proceed with the MVP as pitched — the Fizzy use-case fits the architecture with zero product changes. Before treating Fizzy as the flagship deployment:

1. **Measure Fizzy's retry behavior** (forced failures, watch the deliveries endpoint) — this is the single biggest unknown and it maps directly to the MVP's stop condition.
2. **Keep a reconciliation poll** in the agent during the two-week window; treat retiring it as a follow-up decision, not part of this bet.
3. **Deploy a second provider** (GitHub) alongside Fizzy so the success criteria measure Grapevine, not Fizzy's retry policy.
4. Write the **HMAC verification** into the agent's acceptance criteria using Fizzy's `signing_secret`.

Sources:
- [Fizzy Help: Webhooks](https://help.fizzy.do/3/fizzy-help-guide/67/webhooks)
- [Fizzy API docs](https://github.com/basecamp/fizzy/blob/main/docs/api/README.md)
- [Fizzy API: Webhooks section](https://github.com/basecamp/fizzy/blob/main/docs/api/sections/webhooks.md)
