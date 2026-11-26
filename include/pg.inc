; -----------------------------------------------------------------------------
; pg.inc — PG global constants, structures, and calling conventions.
;
; Target platform : Linux x86-64
; Syntax          : NASM
; Object format   : ELF64
; ABI             : System V AMD64 (args rdi,rsi,rdx,rcx,r8,r9; return rax)
; Linkage         : gcc -no-pie driver; extern C symbols via `call sym wrt ..plt`
;
; Internal helpers preserve callee-saved registers (rbx, rbp, r12-r15).
; -----------------------------------------------------------------------------

%ifndef PG_INC
%define PG_INC

; ---------------------------------------------------------------------------
; Exit codes
; ---------------------------------------------------------------------------
%define EXIT_OK            0
%define EXIT_FAILURE       1
%define EXIT_CONFIG        78     ; EX_CONFIG: bad/missing configuration

; ---------------------------------------------------------------------------
; Log levels
; ---------------------------------------------------------------------------
%define LOG_TRACE          0
%define LOG_DEBUG          1
%define LOG_INFO           2
%define LOG_WARN           3
%define LOG_ERROR          4

; ---------------------------------------------------------------------------
; Boolean
; ---------------------------------------------------------------------------
%define PG_FALSE           0
%define PG_TRUE            1

; ---------------------------------------------------------------------------
; Linux constants
; ---------------------------------------------------------------------------
%define AF_INET            2
%define SOCK_STREAM        1
%define SOCK_DGRAM         2
%define SOL_SOCKET         1
%define SO_RCVTIMEO        20
%define SO_SNDTIMEO        21
%define MSG_NOSIGNAL       0x4000
%define F_GETFL            3
%define F_SETFL            4
%define O_NONBLOCK         0x800

; struct timeval (16 bytes)
struc timeval_t
    .sec      resq 1
    .usec     resq 1
endstruc

; struct timespec (16 bytes)
struc timespec_t
    .sec      resq 1
    .nsec     resq 1
endstruc

%define CLOCK_MONOTONIC    1
%define CLOCK_REALTIME     0

; ---------------------------------------------------------------------------
; Growable byte buffer (buf_t).  `own` != 0 => data was malloc'd by buffer
; module and must be released with buf_free (or stolen with buf_steal).
; ---------------------------------------------------------------------------
struc buf_t
    .data     resq 1            ; pointer to bytes (may be 0 when empty)
    .len      resq 1            ; used bytes
    .cap      resq 1            ; allocated bytes
    .own      resq 1            ; 1 => owns data
endstruc
%define BUF_MIN_CAP        64

; ---------------------------------------------------------------------------
; Arena allocator (arena_t).  Bump allocator over chained malloc'd chunks.
; ---------------------------------------------------------------------------
struc arena_t
    .cur      resq 1            ; current chunk data cursor
    .end      resq 1            ; current chunk end
    .chunks   resq 1            ; head of chunk list (for freeing)
endstruc

struc arena_chunk_t
    .next     resq 1
    .size     resq 1
    ; data follows, 16-byte aligned
endstruc
%define ARENA_DEFAULT_CHUNK  65536
%define ARENA_CHUNK_HDR_SIZE 16

; ---------------------------------------------------------------------------
; JSON value tree (jval).  Values live inside an arena; strings are
; NUL-terminated and unescaped inside the same arena.
; ---------------------------------------------------------------------------
%define JSON_NULL           0
%define JSON_FALSE          1
%define JSON_TRUE           2
%define JSON_NUMBER         3
%define JSON_STRING         4
%define JSON_ARRAY          5
%define JSON_OBJECT         6

%define JNUM_INT            1     ; flag: number is an exact integer (i64)

struc jval
    .type     resd 1             ; JSON_*
    .flags    resd 1             ; JNUM_INT etc.
    .num      resq 1             ; integer value, or f64 bits
    .str      resq 1             ; char*  (JSON_STRING)
    .strlen   resq 1             ; length without NUL
    .key      resq 1             ; char*  (object member key) or 0
    .keylen   resq 1
    .child    resq 1             ; first child (array/object)
    .next     resq 1             ; next sibling
    .nchild   resq 1             ; number of children
endstruc
%define JVAL_SIZE           72

%define JSON_MAX_DEPTH      128
%define JSON_MAX_INPUT      (64 * 1024 * 1024)   ; 64 MiB hard cap

; ---------------------------------------------------------------------------
; Small helpers
; ---------------------------------------------------------------------------

; Read big-endian 16-bit value from memory into ax
%macro RD16BE 1
    movzx eax, word [%1]
    rol ax, 8
%endmacro

; Read big-endian 32-bit value from memory into eax
%macro RD32BE 1
    mov eax, [%1]
    bswap eax
%endmacro

%endif ; PG_INC

; ---------------------------------------------------------------------------
; Runtime configuration (pg_config)
; ---------------------------------------------------------------------------
struc pg_config
    .token          resq 1      ; char* (owned)
    .token_len      resq 1
    .db_path        resq 1      ; char* (owned)
    .shard_count    resq 1      ; 0 = auto (from /gateway/bot)
    .shard_ids      resq 1      ; u64* (owned) or NULL = all
    .shard_id_count resq 1
    .log_level      resq 1
    .rest_base      resq 1      ; char* (owned)
    .gateway_url    resq 1      ; char* (owned)
endstruc

%define PG_SHARD_MAX      256

; ---------------------------------------------------------------------------
; TLS connection (src/net/tls.asm).  Hostname kept for Host headers and SNI.
; ---------------------------------------------------------------------------
struc tls_conn
    .ctx        resq 1            ; SSL_CTX*
    .ssl        resq 1            ; SSL*
    .fd         resq 1            ; cached fd (poll target)
    .host       resq 1            ; char* owned (NUL-terminated)
endstruc
%define TLS_CONN_SIZE     32

; WebSocket opcodes (src/net/ws.asm)
%define WS_OP_CONT        0
%define WS_OP_TEXT        1
%define WS_OP_BINARY      2
%define WS_OP_CLOSE       8
%define WS_OP_PING        9
%define WS_OP_PONG        10
%define WS_MAX_PAYLOAD    (64 * 1024 * 1024)

; ---------------------------------------------------------------------------
; REST client (src/discord/rest.asm)
; ---------------------------------------------------------------------------
struc rest_client
    .t          resq 1              ; tls_conn* (0 = disconnected)
    .fd         resq 1              ; cached socket fd
    .token      resq 1              ; char* (borrowed from pg_config)
    .host       resq 1              ; char* owned
    .base       resq 1              ; char* owned ("/api/v10")
    .buckets    resq 1              ; owned bucket table (REST_BUCKETS*32)
    .hdrbuf     resq 4              ; buf_t: raw response headers
    .pathbuf    resq 4              ; buf_t: full request path scratch
    .authbuf    resq 4              ; buf_t: extra headers scratch
endstruc
%define REST_CLIENT_SIZE 144
%define REST_BUCKETS     128

; HTTP response body modes (src/net/http.asm)
%define HTTP_MODE_CL      0
%define HTTP_MODE_CHUNKED 1
%define HTTP_MODE_EOF     2
%define HTTP_MAX_RESP     (32 * 1024 * 1024)

%define POLLIN            1

; ---------------------------------------------------------------------------
; Discord Gateway session (src/discord/gateway.asm)
; ---------------------------------------------------------------------------
%define GW_ST_CLOSED      0     ; no transport; next connect uses resume_url
%define GW_ST_WAIT_HELLO  1     ; ws established, waiting for HELLO
%define GW_ST_IDENTIFYING 2     ; identify/resume sent, waiting READY/RESUMED
%define GW_ST_READY       3     ; session live

; intents
%define GWI_GUILDS        1
%define GWI_VOICE_STATES  128
%define GWI_DEFAULT       (GWI_GUILDS + GWI_VOICE_STATES)

struc gw_session
    .t            resq 1          ; tls_conn* (0 = down)
    .fd           resq 1          ; cached socket fd
    .token        resq 1          ; borrowed (pg_config.token)
    .url          resq 1          ; borrowed gateway url
    .intents      resq 1
    .shard_id     resq 1
    .shard_count  resq 1
    .seq          resq 1          ; last dispatch sequence number
    .session_id   resq 1          ; owned char* (READY), 0 until ready
    .resume_url   resq 1          ; owned char* (READY), 0 until ready
    .hb_interval  resq 1          ; ms, from HELLO
    .last_hb      resq 1          ; ms timestamp of last sent heartbeat
    .hb_acked     resq 1          ; 1 if last heartbeat was ACKed
    .state        resq 1          ; GW_ST_*
    .stop         resq 1          ; 1 => run loop exits
    .on_dispatch  resq 1          ; void (*)(gw*, const char* t, jval* d)
    .userdata     resq 1          ; opaque, for callback
    .rbuf         resq 4          ; buf_t: inbound ws message
    .out          resq 4          ; buf_t: last built outbound payload
    .hbuf         resq 4          ; buf_t: url host scratch
    .pbuf         resq 4          ; buf_t: url path scratch
endstruc
%define GW_SESSION_SIZE   264

; ---------------------------------------------------------------------------
; Shard launcher (src/discord/sharding.asm)
; ---------------------------------------------------------------------------
struc shard_ctx
    .cfg          resq 1          ; pg_config* (borrowed)
    .shard_id     resq 1
    .shard_count  resq 1
    .on_dispatch  resq 1          ; gateway dispatch callback
    .userdata     resq 1          ; bot context
    .gw           resq 1          ; gw_session* while running
endstruc
%define SHARD_CTX_SIZE    48

; ---------------------------------------------------------------------------
; Track queue (src/music/queue.asm)
; ---------------------------------------------------------------------------
struc track_t
    .key          resq 1          ; owned char*: videoId or URL (unique key)
    .title        resq 1          ; owned char*
    .url          resq 1          ; owned char*: source page URL
    .duration_ms  resq 1
    .requester_id resq 1          ; snowflake
    .requester    resq 1          ; owned char*: display name
    .next         resq 1
endstruc
%define TRACK_SIZE     56

%define LOOP_OFF       0
%define LOOP_TRACK     1
%define LOOP_QUEUE     2

struc queue_t
    .head         resq 1          ; pending tracks (owned)
    .tail         resq 1
    .count        resq 1
    .loop         resq 1          ; LOOP_*
endstruc
%define QUEUE_SIZE     32

; ---------------------------------------------------------------------------
; Audio decoder (src/music/decode.asm) — libavformat/libavcodec/swresample.
; Always decodes+resamples to s16 interleaved stereo 48 kHz (Discord rate).
; ---------------------------------------------------------------------------
struc dec_ctx
    .fmt        resq 1          ; AVFormatContext*
    .codec      resq 1          ; AVCodecContext*
    .swr        resq 1          ; SwrContext*
    .pkt        resq 1          ; AVPacket*
    .frame      resq 1          ; AVFrame*
    .stream     resq 1          ; AVStream*
    .sidx       resq 1          ; audio stream index
    .dur_ms     resq 1
    .eof        resq 1          ; 1 when demuxer+decoder drained
    .rbuf       resq 1          ; owned resampled PCM buffer (bytes)
    .rbuf_pos   resq 1          ; read offset (bytes)
    .rbuf_len   resq 1          ; filled bytes
endstruc
%define DEC_CTX_SIZE     104
%define DEC_RBUF_BYTES   (256 * 1024)

; ---------------------------------------------------------------------------
; Track resolution result (src/music/resolver.asm)
; ---------------------------------------------------------------------------
%define RES_KIND_ERROR    0
%define RES_KIND_VIDEO    1     ; key = 11-char videoId
%define RES_KIND_DIRECT   2     ; key = direct media URL

%define RES_ERR_NET       1     ; transport/network failure
%define RES_ERR_NO_RESULT 2     ; search returned nothing
%define RES_ERR_BOTGATE   3     ; YouTube "sign in to confirm you're not a bot"
%define RES_ERR_NO_STREAM 4     ; video ok but no playable stream URL

struc res_result
    .kind      resq 1
    .key       resq 1            ; owned char*
    .title     resq 1            ; owned char* ("" when unknown)
    .dur_ms    resq 1
    .err       resq 1
endstruc
%define RES_RESULT_SIZE   40

; ---------------------------------------------------------------------------
; Voice connection (src/voice/connection.asm)
; ---------------------------------------------------------------------------
%define VC_ST_DISCONNECTED 0
%define VC_ST_WAIT_HELLO   1
%define VC_ST_WAIT_READY   2
%define VC_ST_WAIT_DESC    3
%define VC_ST_READY        4
%define VC_ST_FAILED       5

struc voice_conn
    .t            resq 1          ; tls_conn* (voice gateway ws)
    .fd           resq 1          ; ws socket
    .udp_fd       resq 1          ; voice udp socket (-1 = none)
    .addr         resb 16         ; sockaddr_in (voice server)
    .guild_id     resq 1
    .channel_id   resq 1
    .user_id      resq 1
    .session_id   resq 1          ; owned char*
    .token        resq 1          ; owned char* (from VOICE_SERVER_UPDATE)
    .endpoint     resq 1          ; owned char* host
    .ssrc         resq 1
    .secret       resb 32         ; transport encryption key
    .have_secret  resq 1
    .mode         resq 1          ; 0 = aead_xchacha20_poly1305_rtpsize
    .hb_interval  resq 1
    .last_hb      resq 1
    .state        resq 1
    .seq          resq 1
    .ts           resq 1
    .ctr          resq 1          ; encryption counter
    .dave_session resq 1          ; DAVESessionHandle
    .dave_enc     resq 1          ; DAVEEncryptorHandle
    .dave_ver     resq 1
    .dave_ready   resq 1
    .rbuf         resq 4          ; buf_t inbound ws message
    .out          resq 4          ; buf_t outbound json scratch
    .hbuf         resq 4
    .pbuf         resq 4
    .on_ready     resq 1          ; void (*)(voice_conn*)
    .userdata     resq 1          ; player*
endstruc
%define VOICE_CONN_SIZE  voice_conn_size

; ---------------------------------------------------------------------------
; Player (src/music/player.asm)
; ---------------------------------------------------------------------------
struc player
    .guild_id     resq 1
    .channel_id   resq 1          ; text channel for the embed
    .msg_id       resq 1          ; now-playing embed message
    .queue        resq QUEUE_SIZE
    .vc           resq 1          ; voice_conn*
    .bot          resq 1          ; bot_ctx*
    .thread       resq 1
    .playing      resq 1
    .stop         resq 1
    .skip_flag    resq 1
    .volume       resq 1          ; 0..150 (%)
    .current      resq 1          ; track_t*
    .enc          resq 1          ; OpusEncoder*
    .started_ms   resq 1
    .voice_ch     resq 1          ; voice channel id (0 = none)
    .session_id   resq 1          ; pending Discord voice session ID
endstruc
%define PLAYER_SIZE      player_size

; interaction dispatch context (discord/interactions.asm)
struc inter_ctx
    .bot          resq 1          ; bot_ctx*
    .gw           resq 1          ; gw_session* (shard that got the event)
    .id           resq 1          ; borrowed char*: interaction id
    .token        resq 1          ; borrowed char*: interaction token
    .guild_id     resq 1
    .channel_id   resq 1
    .user_id      resq 1
    .user_name    resq 1          ; borrowed char*
    .name         resq 1          ; borrowed char*: command name
    .value        resq 1          ; borrowed char*: first option value
    .custom_id    resq 1          ; borrowed char*: component id (buttons)
    .voice_ch     resq 1          ; member's voice channel (0 = none)
    .pcm          resq 1          ; scratch buf_t* for handlers
endstruc
%define INTER_CTX_SIZE   104

; ---------------------------------------------------------------------------
; Bot context (main.asm)
; ---------------------------------------------------------------------------
struc bot_ctx
    .cfg          resq 1          ; pg_config*
    .db           resq 1          ; sqlite3*
    .rest         resq 1          ; rest_client*
    .rest_mutex   resb 40         ; pthread_mutex_t
    .app_id       resq 1          ; owned char* snowflake string
    .bot_user_id  resq 1          ; u64
    .shard_count  resq 1
endstruc
%define BOT_CTX_SIZE     88
