# Grapevine agent operations (slice 03)

How the running agent survives interruptions and how to observe it. The
contract in one line: **the agent redials its own tunnel forever with
bounded backoff; it never retries a webhook.** A drop costs you the
requests in flight — providers must tolerate that (see "Connection retry
vs webhook retry" below).

## Heartbeat and reconnect defaults

| Setting | Default | Meaning |
|---|---|---|
| Receiver ping interval | Action Cable default (~3s) | The receiver's own framework heartbeat; the agent adds **no** second heartbeat protocol. |
| Agent heartbeat window | 15s without any receiver frame | The tunnel is declared dead after this silence on an established connection. |
| Reconnect base delay | 1s | First redial after a drop. |
| Backoff factor | ×2 per consecutive failed dial | Exponential growth. |
| Reconnect max delay | 30s | Hard ceiling; the delay never exceeds this. |
| Jitter | ±20% | Desynchronizes fleets of agents. |
| Ready condition | all hook subscriptions confirmed | The tunnel counts as connected only after the receiver confirms every hook — never on a bare socket open. |

Each dial creates a new **connection generation**. Anything scoped to an
older generation is invalid: a late acknowledgement racing a redial is
dropped, and the receiver-side registry independently evicts the dead
connection and fails only its own pending attempts. Pending in-flight
attempts are cleaned up on disconnect — they are failed, never replayed.

Every hook is resubscribed on every dial; destinations always come from
the local `grapevine.toml`, never from the wire.

## `grapevine status`

```
$ grapevine status                    # or: grapevine status --socket /path/to/sock
tunnel:      connected (uptime 2h 14m)
delivered:   137 webhooks, 0 failures
last event:  +2m 41s after agent start delivered from hooks/gh-ci (8f3a…)
```

- Transport: a **single owner-only Unix-domain socket** (default
  `$TMPDIR/grapevine-agent-status.sock`, override with
  `GRAPEVINE_STATUS_SOCKET` or `--socket`). The agent opens **no inbound
  TCP port** — status is local filesystem IPC only. The socket is chmod
  0600 and lives in a 0700 directory.
- Semantics: each connection receives exactly **one JSON snapshot** and
  the socket closes. There is no streaming, no history, no persistence.
- Two different failures, two different outputs:
  - `no agent running (status socket … is not answering)` — no live
    process owns the socket (crash, never started, stale path).
  - `tunnel: disconnected …` — the agent process is alive and redialing;
    the receiver is unreachable. The `last error:` line names the reason.
- Counters (`delivered`, `failed`) and `last event` describe **this
  process's lifetime only**. They reset on agent restart and prove
  nothing about history or provider identity — metadata is bounded
  (hook name, request id, outcome, time) and never includes bodies,
  tokens or destination URLs.
- `last event` time is rendered as an offset from agent start (the
  snapshot uses a monotonic clock; wall-clock timestamps are not
  fabricated).
- Set `GRAPEVINE_STATUS_SOCKET=off` to run the agent without the status
  socket (e.g. under a supervisor that owns observability).

## Safe shutdown and lifecycle

- `TERM`/`INT` request an **ordered stop**: the signal handler only sets
  a stop flag (Ruby forbids mutex/socket work in trap context); the run
  loop then closes the tunnel, releases the status socket (the file is
  unlinked) and exits 0. A second signal exits immediately.
- Counters are in-memory only; stopping the agent discards them. That is
  by design — status is disposable runtime state, not an event store.
- Stale socket recovery: if a previous agent died without cleanup, a new
  agent verifies the existing socket has no live owner, then removes that
  exact verified path and binds. It never removes a socket another live
  agent is serving (`status unavailable` is logged instead) and never
  touches anything by pattern.
- Path safety: the status socket path is never cleared of regular files
  or symlinks — if one exists there, startup refuses to bind (and logs
  it) instead of destroying operator data. The socket is bound with
  owner-only permissions from creation (umask 077, then 0600) and a
  lost bind race with another agent is reported as "already served",
  never a crash. Shutdown unlinks only the exact socket inode this
  process bound (dev/ino are recorded at bind): a socket placed at the
  path by another process is never destroyed. A listener that accepts
  connections but answers slowly or not at all is conservatively
  treated as live — its socket is never unlinked; an operator must
  stop the hung agent manually.
- Rollback: stop the agent, restore the previous binaries/config, remove
  only the verified stale owner-owned socket. Do not replay requests;
  providers received errors during the downtime.

## Connection retry vs webhook retry

These are different things and only one is automatic:

- **Connection retry (automatic, bounded backoff):** restoring the tunnel.
  This is the entire job of the reconnect loop.
- **Webhook retry (never performed):** the agent and receiver hold no
  queue, no persisted payloads and no delivery replay. A request in
  flight when the tunnel drops returns an error to the provider (typically
  504); the provider's own retry policy is the recovery path. A webhook
  submitted *after* recovery is delivered normally — it is never
  starved by pre-outage traffic, because there is no pre-outage traffic
  left anywhere.

## Upgrading (slice 03 activation)

Receiver and agent are upgraded together; their protocol contract is
unchanged (slice 01/02 wire format only). Restart the agent to activate
reconnect/status behavior; restart the receiver whenever its
configuration changes. Restrict the status socket directory to its owner.
