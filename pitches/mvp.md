---
status: in_progress
pitched: 2026-10-30
started: 2026-11-01
completed: ~
audited: ~
slices: slices/mvp/
---

# Grapevine MVP: a pull-only webhook bridge

## Executive Summary

**Decision requested:** build the Grapevine MVP this cycle — a public receiver plus a dial-out agent that bridges public webhook providers to one internal destination with no inbound ports.

**Expected outcome:** real webhooks from at least two providers delivered to a real internal service for two weeks with zero events lost to tunnel drops.

**Appetite:** one cycle.

**Principal risk:** delivery guarantees rest entirely on provider retries; if an event is lost to a tunnel drop that retries didn't cover, the no-queue decision must be revisited (see Stop Conditions).

## Problem

Private networks are safe precisely because nothing on the public internet can reach into them. But a huge slice of modern automation — CI triggers from GitHub, payment events from Stripe, alerts from monitoring services — is delivered as webhooks: the provider makes an HTTPS call *to you*. If your service lives on a VPN or home lab or internal cluster, that call never arrives.

Today's escape hatches all cost more than the problem:

- **Hosted tunnels** (ngrok, Cloudflare Tunnel, WebhookRelay) work, but they route your traffic — sometimes your payloads — through a third party, run up per-tunnel pricing, and each one is another vendor with credentials to manage.
- **Full webhook platforms** (Convoy, Svix, Hook0) are built for *sending* webhooks to your customers; self-hosting one to receive inbound events means running a database, a queue, and a dashboard to solve what is really a one-pipe problem.
- **Opening a port** through the firewall defeats the entire point of the private network.

What's missing is the boring single-purpose tool: one small public endpoint, one agent inside the network that dials *out*, and the webhooks flowing down that connection to exactly one internal destination. Nothing inbound, nothing general-purpose, nothing to manage beyond a config file.

## Appetite

One cycle. Scope is limited to receiving webhooks from public providers and forwarding them verbatim to one internal destination over a single outbound connection — no signature verification, no transformation, no multi-destination fan-out.

## Business Outcome and Evidence

**Objective:** restore usable automation capacity for the operator's own private-network services (personal tool first; external adoption is a bonus, not a success measure). The bet is a capability bet, not a throughput bet: today, provider webhooks cannot arrive at internal services at all — the baseline is zero, by architecture (webhooks are push-only; private networks are dial-out-only).

**Evidence:** the causal gap is architectural and undisputed; the operator's own friction is the demand evidence, which is proportionate for a one-cycle personal-tool appetite. Hosted alternatives (Tailscale Funnel, Cloudflare Tunnel, smee.io) were weighed in review and set aside in favor of a self-hosted, single-purpose, no-vendor tool.

## Solution

Grapevine is two programs and a config file.

### The public receiver

You run one small service on a public host (a $5 VPS, a container on an existing edge box). It exposes a stable URL per destination:

```
https://grapevine.example.com/hooks/your-service-name
```

Any webhook provider can be pointed at that URL. The receiver does three things only: accept the request, hold it briefly, and hand it down the tunnel. It never inspects payloads, never calls inward on its own, and has no credentials to anything inside your network.

### The private agent

Inside the network you run the Grapevine agent, which **dials out** to the receiver and keeps that one connection alive. All webhook traffic flows to the private network over this connection — the private network accepts no inbound connections from the internet at all. The agent delivers each webhook to one configured local destination:

```toml
# grapevine.toml

receiver = "grapevine.example.com"

[hooks.gh-ci]
token    = "a shared secret pairing agent to receiver"   # pair-only, not per-request auth
forward_to = "http://ci.internal:8080/github-events"
```

### What the user sees

Setup is three steps:

```
$ grapevine pair --receiver grapevine.example.com
✓ Agent registered. Public URL: https://grapevine.example.com/hooks/gh-ci

$ grapevine start
listening for webhooks → http://ci.internal:8080/github-events

$ grapevine status
tunnel:      connected (uptime 2h 14m)
delivered:   137 webhooks, 0 failures
last event:  2026-10-30 09:41 from hooks/gh-ci
```

Breadboard of the flow:

```
   GitHub / Stripe /        public internet         your private network
   any webhook provider
          │                                             (no inbound ports)
          │  HTTPS POST                                     ▲
          ▼                                                │ outbound dial
  ┌─────────────────┐    persistent outbound    ┌──────────┴────────┐
  │  Grapevine      │ ◀──── tunnel (agent ────▶ │  Grapevine agent  │
  │  receiver       │       initiated here)     │                   │
  │  (tiny, dumb,   │                           │  forwards to ONE  │
  │   no secrets    │                           │  internal service │
  │   inward)       │                           │  per hook         │
  └─────────────────┘                           └───────────────────┘
```

Behavioral commitments:

- Webhooks are forwarded **verbatim**: same method, headers, and body the provider sent. If Grapevine can't deliver internally, it responds to the provider with an error so the provider's own retry logic applies.
- If the tunnel drops, the agent redials automatically; the receiver returns errors to providers until it's back, so no events are silently lost. Held-but-undeliverable events are dropped — providers retry, and that is deliberately enough.
- The receiver holds **no long-term queue** and **no payload storage**. Restarting either side loses nothing but the connection.
- Pairing uses one shared secret per receiver; anyone with the config can connect an agent, and the ACL/segmentation inside your network remains the real security boundary — exactly as the README promises.
- The internal destination receives traffic from **anyone who knows the public URL**, not only from the named provider. Destination-side signature verification still works through the verbatim pipe (the provider's HMAC secret never touches Grapevine) and is how the destination authenticates providers — same posture as exposing the service behind ngrok or a port-forward, with a strictly smaller exposed surface.
- "Holds it briefly" means in memory for the life of the delivery attempt — not a buffer, queue, or on-disk payload storage.

## Rabbit Holes

- **Don't build signature verification.** GitHub HMAC checks, Stripe tolerance windows, and per-provider IP allowlists are a swamp of provider-specific quirks; opaque forwarding plus network ACLs is the MVP's security posture. Verification is its own future pitch.
- **Don't add a queue, buffer, or persistence layer.** Once events are stored, you own delivery semantics, replay, dead-lettering, and retention — you've rebuilt Convoy. Relying on provider retries is the deliberate design.
- **Don't build fan-out, filtering, or transformation.** "Just one tiny jq expression" is how webhook platforms are born. One hook definition forwards to one destination, verbatim.
- **Don't make the receiver configurable or programmable from the agent.** The receiver stays dumb; if it grows routing logic or accepts dynamic registration beyond pairing, it becomes an attack surface worth targeting.
- **Don't solve team/multi-tenant usage.** Single operator, single receiver, one config file. Auth between multiple humans is a product, not an MVP.
- **Don't build a dashboard or web UI.** `grapevine status` and log lines are the observability budget.

## No Gos

- Does not verify webhook signatures or source IPs.
- Does not modify, filter, or inspect webhook payloads.
- Does not retry failed internal deliveries on its own (provider retries cover it).
- Does not store or replay past webhooks.
- Does not forward to more than one destination per hook, or to destinations outside the configured list.
- Does not open, or require, any inbound connection from the internet into the private network.
- Does not include a web UI, metrics endpoint, or multi-user accounts.

## Success Signals and Stop Conditions

**Success** (evaluated two weeks after first real deployment): webhooks from at least two real providers (e.g., GitHub and one other) delivered to a real internal service, with **zero events lost to tunnel drops** that provider retries did not cover.

**Stop conditions:**

- A provider-retry gap is demonstrated (an event provably lost because the tunnel was down past the provider's retry window) → revisit the no-queue decision as a separate bet.
- The tunnel requires ongoing babysitting beyond the automated redial → the "nothing to manage" premise has failed; stop and diagnose before extending scope.

## Key Assumptions and Risks

- **Assumption (accepted):** provider retries are sufficient delivery insurance. Supported for GitHub; bounded and disclosed. The stop condition above is the tripwire.
- **Assumption (accepted):** an unauthenticated destination endpoint is acceptable; the destination protects itself (signature verification, ACLs). Verbatim forwarding preserves the headers this requires.
- **Risk (low):** verbatim header forwarding has HTTP edge cases (hop-by-hop headers, Host). Expect small, deliberate decisions here during implementation; they do not change the product bet.
- **Unknown alternative uses of this cycle:** not enumerated; personal-tool appetite makes opportunity cost low.
