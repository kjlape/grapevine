# Review: Grapevine MVP (`pitches/mvp.md`)

- Reviewed: 2026-10-30
- Verdict: **ready_for_betting**
- Betting decision: **approved** (user explicitly approved this reviewed revision on 2026-11-01)
- pitch_sha256: `68cdad86e9d594c657a892dd8f7c013b96766c4475ffea8a69d662ae8c532437`

## The bet

> For self-hosters/VPN-dwelling operators (primarily the author) who need to receive provider webhooks, the push-only nature of webhooks vs. dial-out-only private networks prevents any automation triggered by external events. Enabling receipt via one pull-only tunnel should restore usable automation capacity within one cycle. Appetite: one cycle.

## Evidence ledger

| Claim | Status | Notes |
|---|---|---|
| Webhook-triggered automation is widespread | supported (inferred, general) | Undisputed architectural fact; not quantified, nor needed at this appetite |
| Hosted tunnels "cost more than the problem" | inferred | Not evidenced; free alternatives exist. Mitigated by "personal tool" framing — no market-gap claim is required |
| Provider retries suffice as delivery insurance | supported, bounded | Strong for GitHub; varies by provider. Disclosed in pitch; stop condition is the tripwire |
| Baseline / success observability | resolved in review | Baseline is zero (webhooks cannot arrive today); reliability signal defined below |
| Alternative uses of this cycle | unknown | Accepted; low opportunity cost for a personal tool |

## Objections and dispositions

- **O1 — Security framing thinner than claimed.** Raised: verbatim forwarding delivers unauthenticated traffic from anyone with the URL to an internal service; pitch's "no inbound" language risked overstating safety. User pushed back; on re-derivation against the correct baseline (port-forward/reverse proxy exposure of the destination), the objection **largely dissolved**: Grapevine strictly shrinks the exposed surface, and destination-side signature verification works identically through the verbatim pipe. Residual: one honesty sentence added to the pitch's behavioral commitments. Disposition: **resolved** (wording).
- **O2 — Build-vs-free-alternatives case asserted.** Free options (Tailscale Funnel, Cloudflare Tunnel, smee.io) deliver the same capability at $0. User chose to leave the pitch as-is; the differentiation (self-hosted, single-purpose, no vendor accounts, sensitive payloads) is recorded here. Disposition: **accepted risk / user decision**. A "why not X" section may be added later if external adoption becomes a goal.
- **O3 — No success signal.** Resolved: reliability-only signal (below). Disposition: **resolved**.
- **Minor:** "holds it briefly" vs "no payload storage" inconsistency — clarified as in-memory for the delivery attempt only. Disposition: **resolved**.

## Alternatives considered

1. Do nothing / defer: webhooks simply can't reach internal services; automations don't exist. Consequence accepted as the cost of the status quo.
2. No-build / existing tools: free hosted tunnels considered; rejected by user decision (recorded above), not dominated.
3. Manual delivery: not viable for machine-triggered events.
4. Narrower scope: already minimal (Rabbit Holes / No Gos are aggressive and coherent; one hook → one destination, no queue, no UI).

## Scope decisions

No cuts made; pitch scope already minimal and coherent. Four additions only: executive summary, Business Outcome and Evidence, Success Signals and Stop Conditions, Key Assumptions and Risks, plus two clarity sentences (unauthenticated-destination posture; in-memory hold semantics).

## Gate results

Value: pass · Evidence: pass · Causality: pass · Alternatives: pass · Scope: pass · Evaluation: pass · Feasibility: pass · Risk: pass (accepted, disclosed).

## Success signal (agreed)

Real webhooks from ≥2 providers to a real internal service for two weeks; zero events lost to tunnel drops that provider retries didn't cover. Stop conditions recorded in the pitch.

## Unresolved questions

None blocking. Implementation-level HTTP edge cases (hop-by-hop headers, Host) are expected and belong to slices, not the pitch.

## Human betting decision

**Approved on 2026-11-01.** User explicitly said “approve. proceed”. Before recording approval, the current pitch SHA-256 was confirmed to match the reviewed digest above. Lifecycle-only updates during slicing do not require a new product review.
