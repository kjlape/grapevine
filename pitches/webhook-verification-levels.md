---
status: stub
pitched: ~
started: ~
completed: ~
audited: ~
slices: ~
---

# Webhook verification levels at the receiver

**Status:** stub — fat-marker sketch only. Needs stress-testing before it can be pitched (in particular: whether this reverses an MVP No-Go deliberately or accidentally).

## Problem

Grapevine's public endpoints are open to anyone who knows the URL. The MVP's security posture says so explicitly: destination-side signature verification is the answer, and it deliberately lives in the agent, not Grapevine. That works when the destination is code you control and write anyway (the Fizzy agent). It stops working as soon as any destination is:

- an off-the-shelf or third-party service that can't verify signatures itself,
- a quick script someone didn't harden, or
- a fan-out case where every destination would each re-implement the same check.

Meanwhile the ecosystem data (Svix, State of Webhooks 2027) says: ~59% of providers sign with HMAC-SHA256 and rising, but ~6% offer no verification at all, and the rest use a zoo of schemes — static secret headers, bearer tokens, HMAC-SHA1, per-provider quirks. Standard Webhooks (HMAC over id+timestamp+payload) is becoming the default at AI APIs (OpenAI, Anthropic, Gemini) and a handful of others, but adoption among the long tail is still ~8%.

So there is no single scheme to implement once. There *is* a small set of increasingly-specific verification levels that map cleanly onto config, not code-per-provider.

## The idea: a verification ladder per hook

Each Grapevine hook declares a verification level in config. Levels:

0. **None** — current behavior. Explicit, logged, the default.
1. **Generic HMAC** — config gives secret + where to find the signature (header name, algorithm, payload-e or header-e signing recipe, optional timestamp header + tolerance). Covers the majority of providers, including Fizzy, without provider-specific code.
2. **Standard Webhooks profile** — the three-header spec (`webhook-id`, `webhook-timestamp`, `webhook-signature`; HMAC-SHA256 or ed25519). One implementation covers every adopter; also covers the ~3% that sign the same way under different header names.
3. **Specialty verifiers** — named implementations for specific providers whose schemes resist the generic config (e.g., GitHub's `x-hub-signature-256` if it doesn't fit rung 1, Twilio's request signing, Slack's). Added as needed, one at a time, driven by real deployment need.

Failure semantics are part of the ladder, not an afterthought: a failed verification is rejected at the receiver (so junk never reaches the tunnel or the agent), logged, and surfaced in `grapevine status`.

## Why Grapevine and not the agent

- Verification at the receiver means unauthenticated junk is dropped before it consumes tunnel bandwidth or wakes the destination.
- One place to configure secrets per hook, instead of every destination re-implementing (or forgetting) the check.
- It converts the MVP's honest "this endpoint is public-knowledge-equivalent" footnote into an actual defense, without changing the transport model.

**But this must be owned as a posture change.** The MVP deliberately No-Go'd receiver-side verification. This pitch reverses that on purpose: the MVP's rationale (keep the receiver verbatim-and-dumb, put intelligence at the destination) holds for *transport*, but verification turned out to be config-shaped, not intelligence-shaped. Say that plainly in the full pitch; don't relabel it as closing a gap.

## Appetite

Half a cycle or less, starting at rungs 0–1. Rung 2 only if the generic HMAC config can't express the Standard Webhooks scheme cleanly. Rung 3 is explicitly not in the initial bet — it's the escape hatch that keeps rungs 1–2 honest.

## Risks and open questions

- **Secrets management:** signing secrets in the hook config means Grapevine now holds credentials. Where do they live, how are they read at start, what shows up in logs/status output? (Must never echo secrets.)
- **Replay protection:** a timestamp-tolerance check belongs in rung 1, not deferred — Fizzy ships `X-Webhook-Timestamp`, and most providers still don't sign timestamps, so the receiver accepting both modes must be honest about which hooks are replay-protected.
- **Rung-1 config ergonomics:** can the generic recipe actually express real providers (Stripe signs with a `t=`/`v1=` prefixed header scheme; Slack concatenates)? Prototype against 3–4 real providers before pitching — if rung 1 needs provider-specific branches anyway, the ladder collapses and rung 3 is the whole design.
- **Interaction with MVP evaluation:** don't do this during the two-week window. Land it after, with Fizzy's verification as the first real rung-1 deployment.

## Evidence

- Svix, [The State of Webhooks 2027](https://www.svix.com/state-of-webhooks-2027.pdf): 59% HMAC-SHA256 (up from 35% in 2023), 40% signed timestamps, 6% no verification path documented, 20/257 providers send Standard Webhooks headers.
- [Standard Webhooks spec](https://www.standardwebhooks.com) — adopted by OpenAI, Anthropic, Google Gemini, Twilio, PagerDuty, et al.
- Fizzy ships `signing_secret` + `X-Webhook-Signature` + `X-Webhook-Timestamp` — the natural first rung-1 deployment.
- Local: `pitches/mvp-gap-analysis-fizzy.md` Gap 3 (verification assigned to the agent under the MVP posture).
