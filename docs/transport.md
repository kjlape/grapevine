# Grapevine transport contract (slice 01)

One public receiver (single-process Puma, Rails/Action Cable) plus one
private agent that dials **out** over a single authenticated WebSocket
and forwards each webhook verbatim to exactly one configured local
destination.

## Configuration (receiver, environment)

| Variable | Meaning | Default |
|---|---|---|
| `GRAPEVINE_PAIR_TOKEN` | receiver-wide agent shared secret (provision out of band; never committed) | none — Cable connections rejected when unset |
| `GRAPEVINE_HOOKS` | static comma-separated hook names (the entire route table) | none |
| `GRAPEVINE_DELIVERY_TIMEOUT` | seconds an ingress request waits for the destination outcome | 15 |
| `GRAPEVINE_MAX_BODY_BYTES` | maximum accepted request body, read fully into memory | 1048576 |
| `GRAPEVINE_MAX_INFLIGHT` | maximum concurrently waiting deliveries; excess is rejected, never queued | 20 |
| `GRAPEVINE_ALLOWED_ORIGINS` | exact `Origin` values accepted at the Cable handshake (production) | localhost regex in dev/test, none in production |

## Configuration (agent, environment)

`GRAPEVINE_RECEIVER_URL`, `GRAPEVINE_HOOK`, `GRAPEVINE_TOKEN`
(= receiver's `GRAPEVINE_PAIR_TOKEN`), `GRAPEVINE_DESTINATION` (e.g.
`http://127.0.0.1:4000`), optional `GRAPEVINE_DELIVERY_TIMEOUT`.

```sh
bin/rails server            # receiver (development)
bin/grapevine               # agent
```

## Wire protocol

Envelopes are JSON. Request: `type=id hook method path headers
body_b64`; response: `type=id status headers body_b64`. Bodies are
base64 so opaque binary bytes (HMAC inputs, protobuf, gzip) survive
JSON losslessly. The receiver never parses payload content.

## Preservation rules and unavoidable exceptions

**Preserved end-to-end:** method, query string, body bytes, and
all end-to-end headers (including signing headers such as
`X-Hub-Signature-256`, and repeated values — see below).

**Exceptions (documented, explicit):**

- `Host` — rewritten by the destination's HTTP stack.
- Request path — the destination receives its own configured endpoint path; the original **query string** is preserved verbatim.
- Hop-by-hop headers (`Connection`, `Keep-Alive`, `TE`, `Trailer`,
  `Transfer-Encoding`, `Upgrade`, `Proxy-*`) and `Content-Length` are
  stripped in both directions; framing is re-derived by each HTTP stack.
- **Repeated headers:** Rack joins repeated request header values with
  `", "` before we see them. Values are forwarded verbatim as the
  comma-joined string; this is a known Rack limitation. Responses use
  the same join rule on the agent side.
- `Accept-Encoding` semantics: the agent's `Net::HTTP` may negotiate
  content encodings with the destination; response bodies are returned
  as received.

## Outcome semantics

- **Success** means the destination returned a response inside the
  deadline. Transport success (a channel write) is never treated as
  delivery success.
- `503` — no attached agent, or in-flight limit reached (rejected, not
  queued). `504` — timeout or failed/ambiguous delivery. `404` — hook
  not in the static allowlist. `413` — body over limit.
- Destination responses pass through verbatim, including non-2xx
  status. **Redirects are never followed.**
- **At-least-possible duplicate delivery:** if the destination commits
  but the acknowledgement is lost (timeout, disconnect), the receiver
  returns `504` and does not replay internally. Destinations must
  tolerate duplicates; providers' own retries are the only recovery.
- Only the connection that owns an attempt can complete it; late or
  stale-connection acknowledgements are discarded.
- Disconnects fail every pending attempt of that agent immediately. When the agent cannot reach the destination at all it reports an explicit delivery-failure frame (no fabricated HTTP status travels the wire); the receiver answers the provider `504`.

## No persistence

Incoming bytes are captured by a first-line Rack middleware
(`Grapevine::RawBodyBuffer`) into memory before any parameter-parsing
middleware can consume `rack.input`; the ingress controller never
parses payloads and never touches parameter-parsed bodies.

Webhook envelopes are transmitted directly to the attached agent's
channel in the receiver process. Nothing is stored in Solid Cable, any
database table, or any tempfile; bodies are held in memory only, once.
Single-process Puma (`config/puma.rb` pins workers to 1) is a hard
requirement — the in-process attachment registry cannot be split across
workers. Acknowledgements are processed on the Action Cable worker
pool, so waiting ingress threads cannot starve them.

## Security posture

The Cable endpoint authenticates only the receiver-wide secret
(constant-time compare); the generated account/UI scaffold is dormant
and unrelated. Subscriptions are rejected for any hook outside
`GRAPEVINE_HOOKS`; agents cannot register hooks or supply destinations.
Agents send their receiver origin as `Origin`; production must set
`GRAPEVINE_ALLOWED_ORIGINS` to the receiver's public origin. The agent
verifies TLS certificates (`VERIFY_PEER`) — use `https://` receiver
URLs outside development.
