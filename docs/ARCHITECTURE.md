# PG — Architecture

PG is a production Discord music bot written in **pure x86-64 assembly**
(NASM, System V ABI, Linux/ELF). Every translation unit under `src/` is
hand-written assembly; `gcc` is used only as a linker driver (crt startup +
dynamic libraries). C libraries are consumed through the PLT exactly as a C
compiler would call them.

```
                ┌────────────────────────────────────────────────┐
                │                    main.asm                     │
                │  config → db → rest → shard plan → spawn → join │
                └───────┬───────────────┬───────────────┬────────┘
                        │               │               │
        ┌───────────────▼──┐   ┌────────▼────────┐  ┌──▼──────────────┐
        │ discord/         │   │ music/          │  │ voice/          │
        │  rest.asm  REST  │   │  resolver.asm   │  │  connection.asm │
        │  gateway.asm WS  │   │  youtube.asm    │  │  transport.asm  │
        │  sharding.asm    │   │  queue.asm      │  │  encryption.asm │
        │  interactions.asm│   │  decode.asm     │  │  dave.asm       │
        │  commands.asm    │   │  player.asm     │  │  playback.asm   │
        └───────┬──────────┘   └────────┬────────┘  └──┬──────────────┘
                │                       │              │
        ┌───────▼───────────────────────▼──────────────▼───────┐
        │ net/ (socket, tls/OpenSSL, http, ws)                  │
        │ utils/ (memory, string, buffer, logging, config, json)│
        │ database/ (sqlite wrapper + migrations)               │
        └───────────────────────────────────────────────────────┘
```

## Module map

| Path | Responsibility |
| --- | --- |
| `src/main.asm` | Boot sequence, dispatch routing (READY / INTERACTION_CREATE / VOICE_*), signal handling (SIGINT/SIGTERM → graceful stop), shutdown ordering. |
| `src/utils/memory.asm` | `pg_malloc`/`pg_zalloc`/`pg_realloc`/`pg_free` (malloc family with OOM abort + caller tracking), arena allocator (JSON/scoped parses), `memcpy_fast`. |
| `src/utils/string.asm` | Length/span helpers, case-insensitive compare, `u64`/`i64` decimal parsing/printing, base64 (std + url-safe), hex. |
| `src/utils/buffer.asm` | Growable `buf_t` (data/len/cap) with `printf`-style formatting (`buf_vprintf` — hand-rolled formatter, no libc varargs). |
| `src/utils/logging.asm` | Leveled logging (trace..error), RFC3339 UTC timestamps via `clock_gettime`/`gmtime_r`, **token redaction** before every write, mutex-serialized stderr writes. |
| `src/utils/config.asm` | Env > config file precedence. Keys: `PG_TOKEN`, `PG_DATABASE`, `PG_SHARD_COUNT`, `PG_SHARD_IDS`, `PG_LOG_LEVEL`, `PG_CONFIG` (file path). Defaults: `./data/pg.sqlite`, 1 shard auto, INFO. Token validation: ≥20 chars, exactly 3 dot-separated parts. |
| `src/utils/json.asm` | Arena-allocated DOM parser (objects/arrays/strings/numbers/true/false/null), snowflake-safe `i64` numbers, `\uXXXX` + surrogate-pair unescaping, path accessors `json_obj_get` / `json_get_str` / `json_get_u64`. |
| `src/database/sqlite.asm` | `sqlite3_open_v2` (WAL, FULLMUTEX), bind with `SQLITE_TRANSIENT`, step/column helpers. |
| `src/database/migrations.asm` | Version table + 3 schema versions: `guild_config` (volume, default channel), `prefs`, queue persistence. CRUD for guild settings. |
| `src/net/socket.asm` | `getaddrinfo` + non-blocking `connect` + `poll` + `SO_ERROR` verification with timeout, poll wrapper, close. |
| `src/net/tls.asm` | OpenSSL client: context per connection, SNI, hostname verification, `SSL_read`/`SSL_write` with deadline loops, `SSL_shutdown`. |
| `src/net/http.asm` | URL splitter (scheme/host/port/path), request builder (headers, auth), response parser (status, headers, chunked transfer, content-length), `http_request` one-shot. |
| `src/net/ws.asm` | RFC 6455 client: handshake (`Sec-WebSocket-Key` from `getrandom(2)`, `Sec-WebSocket-Accept` validation), frame reader with continuation + control frames (ping→pong auto-reply), masked sender, close frame echo **exposing close code + reason to the caller**. |
| `src/discord/rest.asm` | REST client: `Authorization: Bot <token>`, JSON content type, status/429 handling, mutex-protected (shared by command handlers). |
| `src/discord/gateway.asm` | Gateway session driver: identify/resume, heartbeat scheduling with zombie detection (unacked heartbeat → reconnect), dispatch fan-out (op 0 `t` field), op 7 reconnect, op 9 invalid-session (resumable flag), **close code 4004 → fatal auth error**, exponential backoff 1s→60s. |
| `src/discord/sharding.asm` | Shard id expansion (all or subset via `PG_SHARD_IDS`), staggered spawn (5s/concurrency), one pthread per shard, join/stop all. |
| `src/discord/interactions.asm` | Application command registration (11 slash commands), interaction dispatch: ack → route → followup webhook post. |
| `src/discord/commands.asm` | Command table: name → handler routing. |
| `src/commands/*.asm` | The 11 commands: `setup play pause resume skip stop queue nowplaying volume leave help`. |
| `src/music/resolver.asm` | Input → track (URL / search); delegates YouTube. |
| `src/music/youtube.asm` | Inner-tube-style player/search client. **Known limitation**: YouTube serves a "not a bot" login wall to datacenter IPs; resolver reports it cleanly. |
| `src/music/queue.asm` | Per-guild FIFO queue with mutex, push/pop/remove-at, persistence hooks. |
| `src/music/decode.asm` | libavformat/libavcodec/libswresample → Opus frames 48kHz stereo, duration probing. |
| `src/music/player.asm` | Player thread per guild: queue → decode → voice send loop, speaking flags, now-playing state, volume. |
| `src/voice/connection.asm` | Voice gateway (op 0-8), session description, SSRC/UDP endpoint setup, VOICE_STATE/SERVER glue. |
| `src/voice/transport.asm` | UDP socket, IP discovery (little-endian port), keepalive. |
| `src/voice/encryption.asm` | Transport encryption `aead_xchacha20_poly1305_rtpsize`: nonce = 24B `[counter_be32][20×0]`, AAD = RTP header, libsodium `crypto_aead_xchacha20poly1305_ietf`. |
| `src/voice/dave.asm` | libdave C-API bindings: MLS session (key package / proposals / commit / welcome / external sender), key ratchet, per-SSRC encryptor, passthrough mode. |
| `src/voice/playback.asm` | Opus encoder (libsodium sibling: libopus), 20ms frame pacing, bitrate control. |

## Threading model

- **Main thread**: config, DB, REST bootstrap, command registration, shard spawn/join, signal wait.
- **Shard threads** (one per shard id): gateway session loops (connect/hello/identify/heartbeat/pump) with per-session state and its own buffers.
- **Player threads** (one per guild with an active voice connection): decode → encrypt → UDP send at frame pace.
- Shared state is guarded by mutexes: `rest_mutex` (REST client), `log_mutex` (stderr), per-queue mutexes, per-player state. JSON trees and arenas are thread-local (created per message handling).

## Stack alignment law (critical for hand-written asm)

System V AMD64 requires `rsp ≡ 0 (mod 16)` at every `call` instruction (so the
callee sees `rsp+8` 16-aligned).  Violations do **not** fail fast — they
detonate later inside libc/OpenSSL/SQLite SSE code (`movaps` on a misaligned
stack, e.g. inside `malloc` or `pthread_create`).  All frames follow:

```
func:
    push    rbp             ; rsp ≡ 0
    mov     rbp, rsp
    <K pushes>              ; each flips parity
    sub     rsp, S          ; S ≡ 8K (mod 16)   → rsp ≡ 0 at call sites
```

`scripts/check_align.py` audits every frame against this rule (including the
no-`sub` case where K must be even) and `scripts/scan_calls.py` simulates
per-function stack depth to catch call sites with odd argument-push counts.
Run both after touching any prologue:

```sh
python3 scripts/check_align.py   # frame audit
python3 scripts/scan_calls.py    # call-site audit
```

## DAVE (E2EE) integration

Discord enforces DAVE end-to-end encryption for voice since 2026-03-02
(gateway close code 4017 for clients that do not negotiate MLS). PG links
`libdave` (static) plus its dependencies `mlspp`, `bytes`, `hpke`,
`tls_syntax`; see `scripts/build-libdave.sh` for the pinned, reproducible
build (namespace `mlspp`, `DISABLE_GREASE=ON` — matching the official vcpkg
overlay port). `src/voice/dave.asm` wraps the C API:
`daveSessionCreate/Init/ProcessProposals/ProcessCommit/ProcessWelcome`,
key ratchet retrieval, and `daveEncryptorEncrypt` for the RTP payload after
the transport envelope. When the guild/session does not negotiate DAVE, the
encryptor is switched to passthrough and only the xchacha20 transport layer
applies.

## Error handling and exit codes

| Code | Meaning |
| --- | --- |
| 0 | clean shutdown (signal or gateway stop) |
| 1 | runtime failure (DB open, REST client) |
| 78 | configuration error (`EX_CONFIG`) |

Gateway close 4004 (auth failure) is fatal: the shard logs
`gateway closed with 4004 (auth failure) — check PG_TOKEN`, stops all shards,
and the process exits 0 after cleanup (a misconfigured token is an operator
input problem, not a program failure; the log carries the diagnostic).

## Testing

14 unit-test binaries (`make test`), each linking only the modules it needs:
`test_util`, `test_json`, `test_config`, `test_sqlite`, `test_queue`,
`test_shard`, `test_rtp` (AEAD round-trip against libsodium vectors),
`test_opus`, `test_decode` (wav fixture), `test_http` (url split + parser +
optional live TLS via `PG_LIVE_NET=1`), `test_ws` (mock server handshake,
fragmentation, masking, close), `test_gateway` (mock session: READY,
heartbeat, invalid-session, op 7 reconnect), `test_youtube`, `test_rest`.
`make integration` runs live-network checks (`integration/run.sh`).
