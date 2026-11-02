# Grapevine two-week delivery evaluation

> **STATUS — NOT STARTED / BLOCKED.** The evaluation window opens only
> after a real first deployment, which has **not** happened. The fields
> below are deliberately empty. No delivery IDs, outcomes, or dates are
> invented. The **operator is the evaluation owner** — this document is
> a form for them to complete, not a receiver event store and not a
> substitute for provider-side evidence.

## Ownership and dates

| Field | Value |
|---|---|
| Evaluation owner | **operator** (fill in name) |
| First real deployment date | _not performed — date unknown_ |
| Two-week reconciliation due | _first-deployment date + 14 days_ |
| Providers under evaluation | _operator: at least two, named here_ |
| Internal destination | _operator: named service + endpoint_ |

## Stop condition (from the pitch)

If demonstrated loss exceeds provider retry coverage — i.e. real
webhook events are lost to tunnel drops that the providers' own retry
behavior did not cover — **invoke the pitch stop condition and halt
scope expansion** rather than adding a queue. Do not silently extend
the MVP.

## Checklist — at deployment

- [ ] `bin/grapevine-smoke --receiver https://<host> --hook <hook> --public` passes.
- [ ] Both providers point at `https://<host>/hooks/<name>`.
- [ ] Controlled delivery from each provider succeeded and the
      destination receipt was confirmed (provider delivery ID below).
- [ ] Retry behavior checked **from provider documentation/settings or
      controlled attempts** — never assumed. Record what was verified
      per provider: does it retry on 503/504? What window/backoff?
- [ ] One deliberate provider-retried request delivered after reconnect
      (loss-of-acknowledgement duplication is accepted by the
      destination; no exactly-once is promised).
- [ ] `bin/grapevine status` agreed with the observed tunnel state.

| Provider | Delivery ID at t0 | Destination receipt | Retry policy verified (how) |
|---|---|---|---|
| _provider 1_ | | | |
| _provider 2_ | | | |

## Checklist — two weeks later

- [ ] Reconcile each provider's delivery IDs/outcomes against
      destination receipts for the full window. **Bridge counters are
      not proof of zero loss** — use provider and destination evidence.
- [ ] Record every gap: events lost to tunnel drops that provider
      retries did not cover.
- [ ] If any such gap exists → stop condition: record it, halt
      expansion, open a diagnosis/separate bet.
- [ ] If no gap: record the evidence and close the cycle honestly.

| Provider | Deliveries sent (provider-side) | Receipts at destination | Uncovered losses |
|---|---|---|---|
| _provider 1_ | | | |
| _provider 2_ | | | |

## Honest-record rule

Record failure or inability to verify exactly as it is. Operational
evaluation notes live here; they are never copied into the receiver's
database and no webhook payload bodies or credentials belong in this
file.
