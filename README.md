# PG

PG  is an experimental Discord music bot whose every
instruction is hand-written **x86-64 assembly** (NASM, System V ABI,
Linux/ELF). There is no C source file in this project: `gcc` appears only as
a linker driver. All external functionality — TLS, SQLite, Opus, libsodium,
FFmpeg/libav, libdave — is called through the PLT from assembly.

```
$ wc -l src/*.asm src/*/*.asm | tail -1
19001 total
```

## Features

- 11 slash commands: `/setup /play /pause /resume /skip /stop /queue
  /nowplaying /volume /leave /help`
- Persistent player embeds with interactive buttons
- Real voice playback: YouTube → libav decode → Opus 48 kHz stereo →
  RTP/xchacha20poly1305 → UDP
- DAVE end-to-end encryption via libdave (MLS) — mandatory on Discord voice
  since 2026-03-02
- Gateway sharding (auto count via `/gateway/bot`, subset selection,
  staggered identify), heartbeat + zombie detection, resume, op 7/9 handling,
  close-code-aware reconnect policy, exponential backoff
- REST client with rate-limit awareness and token redaction in logs
- SQLite persistence (WAL): guild volume/config, preferences, queue state
- Config: environment > config file, with sane defaults
- Graceful shutdown on SIGINT/SIGTERM (drains shards and player threads)

## Requirements

- Linux x86-64, NASM ≥ 2.15 (`tools/usr/bin/nasm` is vendored as a
  fallback), gcc (link driver only)
- OpenSSL ≥ 3 (libssl/libcrypto), libsodium, libopus, SQLite3,
  FFmpeg 7 (libavformat 61 / libavcodec 61 / libavutil 59 /
  libswresample 5)
- libdave + mlspp (built by `scripts/build-libdave.sh`; needs g++ ≥ 12 with
  C++17, cmake/ninja — fetched into a project-local venv if missing — and
  network access to github.com)

Check everything: `make check-deps`.

## Build

```sh
./scripts/build-libdave.sh   # once; populates third_party/dave-dist
make release                 # → ./pg          (-Ox)
make debug                   # → ./pg          (DWARF + PG_DEBUG)
make test                    # 14 unit-test binaries
make integration             # live-network checks (optional, PG_LIVE_NET=1)
```

## Configuration

Environment (highest precedence) or a config file (`PG_CONFIG=/path`, or
default `./.pg.env` / `./.env`):

| Key | Default | Meaning |
| --- | --- | --- |
| `PG_TOKEN` | — (required) | Discord bot token (3 dot-separated parts) |
| `PG_DATABASE` | `./data/pg.sqlite` | SQLite path (WAL mode) |
| `PG_SHARD_COUNT` | `auto` | Total shards; `auto` = ask `/gateway/bot` |
| `PG_SHARD_IDS` | all | CSV subset to run in this process, e.g. `0,1` |
| `PG_LOG_LEVEL` | `info` | `trace debug info warn error` |
| `PG_CONFIG` | — | Explicit config file path |

See `.env.example`. Logs redact the bot token.

## Run

```sh
PG_TOKEN="MTIzNDU2Nzg5MDEyMzQ1Njc4.GxmxXx.xxxxxxxxxxxxxxxxxxxxxxx" ./pg
```

Boot sequence: config → DB open/migrate → REST client → command registration
(non-fatal on failure) → shard plan (auto via `/gateway/bot`, fallback 1) →
spawn shards (staggered 5s/concurrency) → run until signal or fatal gateway
close. Exit codes: `0` clean, `1` runtime failure, `78` configuration error.

A wrong `PG_TOKEN` is reported exactly once:
`gateway closed with 4004 (auth failure) — check PG_TOKEN`, then the bot
exits instead of hammering the gateway.

## Layout

```
src/main.asm          boot, dispatch routing, signals
src/utils/            memory arena, strings, growable buffers, logging,
                      config, JSON DOM parser
src/net/              socket, TLS (OpenSSL), HTTP, WebSocket (RFC 6455)
src/discord/          REST, gateway, sharding, interactions, command table
src/commands/         the 11 slash commands
src/music/            resolver, youtube, queue, decode (libav), player
src/voice/            voice gateway, UDP transport, AEAD RTP, DAVE, playback
src/database/         SQLite wrapper + migrations
tests/                14 unit-test binaries + fixtures
scripts/              build-libdave.sh, check_align.py, scan_calls.py
docs/ARCHITECTURE.md  module map, threading model, alignment law
integration/run.sh    live integration checks
```

## Known limitations

- **YouTube resolver**: YouTube answers "not a bot" login walls to
  datacenter IPs; on such networks `/play` reports the limitation instead of
  hanging. Direct URLs work wherever the media is reachable.
- One voice connection per guild (by design), one player thread per guild.

## Assembly-specific notes

- **Stack alignment law**: every frame keeps `rsp ≡ 0 (mod 16)` at call
  sites (`sub rsp, S` with `S ≡ 8K mod 16` after K pushes). Audited by
  `scripts/check_align.py` + `scripts/scan_calls.py`; misalignment detonates
  inside libc SSE paths (`malloc`, `pthread_create`) far from the cause.
- The vendored nasm fallback lives at `tools/usr/bin/nasm`.
- `make clean` removes `build/` and `pg`; third_party artifacts are kept.
