# Engine control IPC (version 1)

Contract: `contracts/ipc.schema.json`. Server: `src/ipc.rs`. Client: `services/control/lib/engine_client.rb`.
Shared conformance fixtures: `contracts/fixtures/ipc/` and `contracts/fixtures/scenes/` (run by both Rust and Ruby suites).

## Transport
- Unix domain socket, default `/run/stephania/engine.sock`, override with `STEPHANIA_ENGINE_SOCKET` (`off` disables).
- Socket mode `0660`; access is restricted by owner/group and the systemd `RuntimeDirectory` (mode `0750`).
- Linux peer credentials (SO_PEERCRED) are checked on accept: root, the engine's own uid and uids listed in `STEPHANIA_IPC_ALLOWED_UIDS` (comma separated) are allowed; others receive `forbidden` and are closed. If credentials cannot be read on Linux the connection is refused. An invalid `STEPHANIA_IPC_ALLOWED_UIDS` disables the socket (engine keeps running).
- A pre-existing socket at the path is treated as stale and replaced. Any other file type makes binding fail; nothing else is deleted.
- Bind failure is logged and the engine keeps running (media plane never depends on management).
- The transitional loopback HTTP API is off unless `STEPHANIA_LEGACY_HTTP` names a loopback address (`127.0.0.1:8787` in the Virtual Lab); production units never set it, and a non-loopback address is refused at start.

## Framing
`u32` big-endian length, then that many bytes of UTF-8 JSON. Length 0 or > 65536 is a framing error: the server answers once with `request_id: null` and closes the connection. Several requests may be sent sequentially on one connection; each receives exactly one response with the same `request_id`.

## Bounds
- 8 concurrent connections; the 9th receives `busy` and is closed.
- 5 s read/write timeout per connection; each connection runs on its own thread, never on a media thread.

## Messages
```json
{"version":1,"request_id":"req-001","method":"engine.status","params":{}}
{"version":1,"request_id":"req-001","ok":true,"result":{...}}
{"version":1,"request_id":"req-001","ok":false,"error":{"code":"invalid_params","message":"..."}}
```
Unknown top-level properties are rejected.

| Method | Params | Result / behaviour |
|---|---|---|
| `engine.status` | none | `instance_id` (random per process; change ⇒ engine restarted), `uptime_ms`, `state`, `streaming_requested`, `native_worker_running`, `youtube_ingest_confirmed` (always `false`), `restart_attempts`, `last_error`, `native_worker_started_unix_ms` (when the running native worker started, for elapsed on-air time; `null` while none runs) |
| `engine.capabilities` | none | `ipc_version`, `methods`, `scene_versions`, `program_apply` and `compositor` (`true` unless `STEPHANIA_COMPOSITOR=0`), `phone_camera:false`, `max_frame_bytes`, `instance_id` |
| `stream.start` | none, or `{output}` | `accepted:true` — request taken; not ingest confirmation. `output` is the RTMPS destination with the stream key (`rtmps://host[:port]/app/key`), sent by control from its stored setting (docs/AUTH.md); without it the engine uses `STEPHANIA_OUTPUT` (development). The destination holds for this start and its retries. `invalid_params` for a malformed output (the message never contains it), `engine_start_failed` when none is configured or on another configuration error. The output is a secret: the engine never logs, reports or echoes it |
| `stream.stop` | none | `accepted:true, streaming_requested:false` (cooperative stop) |
| `scene.validate` | `{scene}` | Independent engine validation of draft scene v1 |
| `scene.apply` | `{scene, scene_id, revision, transition?}` | Validates (scene v1 or v2, docs/SCENE.md), loads image assets, then succeeds only after the media thread acknowledges frame-boundary application. Fails closed (Program unchanged) with `program_inactive` when no stream runs, `program_timeout` when the Program is not on air within 4 s of the request being read (one deadline for asset load, preparation and the ack; after it the Program is never applied, so clients must wait longer: control waits 6 s for this method), `not_implemented` when `STEPHANIA_COMPOSITOR=0`, `invalid_scene` (asset_unavailable) for a missing asset. `transition`: `{type:cut}` or `{type:fade,duration_ms:1..5000}` |
| `audio.status` | none | Per-input config/state/levels, master level, resync and limiter counters (docs/AUDIO.md) |
| `audio.configure` | `{inputs}` | Validates and applies input config live; returns the new status |

## Not yet implemented
Cancellation, idempotency keys, `source.*`, `metrics.snapshot`, server-pushed events.

## Restart reconciliation
The engine keeps no state across restarts; it always starts idle (it never stores the destination or the stream key). The control service records the last seen `instance_id` and reports `engine_restarted: true` on `/api/v1/status` when it changes, so clients re-read state instead of assuming a stream is still running.

Desired streaming state lives in control, not in the engine (`services/control/lib/stream_intent.rb`). The operator's start is the opt-in to recovery (§27: manual initial start, persisted recovery): it covers engine restarts until the stream is stopped, and never a new boot.

- `POST /api/v1/stream/start`, once the engine accepted `stream.start`, writes `stream-intent.json` (0600, beside `control.db` on `/data`, no secrets) with the engine's `instance_id`, the boot ID (`/proc/sys/kernel/random/boot_id`) and the time. `POST /api/v1/stream/stop` deletes it, even when the engine is unreachable.
- Control polls `engine.status` from start-up (once a second). When a new engine instance appears (after a crash, an OOM kill or `steph restart engine --while-live`) and is not streaming, control re-applies the stored audio configuration and then sends `stream.start` with the stored destination, as the operator's start did. It publishes `stream.resumed` on `/api/v1/events`.
- It does not resume: after a reboot or power cut (another boot ID: the first start of a boot stays manual, §27); when the engine instance the stream ran on reports `streaming_requested: false` (it stopped on its own after a final error such as a rejected key, or was stopped over its socket), which ends the intent; or after 3 resumes within 10 minutes (an engine that dies on every start). The last two and a refused `stream.start` drop the intent and publish `stream.resume_abandoned`; the operator starts again by hand.
- The Program scene is not re-applied: a resumed stream starts with the engine's default composition until the next `scene.apply`.
