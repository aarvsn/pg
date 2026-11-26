; -----------------------------------------------------------------------------
; player.asm — per-guild player: queue + voice connection + playback thread.
;
; One thread per active guild drives BOTH the voice gateway pump (between
; audio frames) and the paced 20 ms opus frame sender.
;
;   player* pl_get_or_create(bot rdi, guild_id rsi, channel_id rdx)
;   player* pl_find(guild_id rdi)
;   void pl_destroy(player* p)              ; stops thread, frees all
;   i32  pl_start(player* p)                ; spawn playback thread
;   void pl_enqueue(player* p, track_t* t)  ; + auto start
;   void pl_set_voice_session(guild rdi, session cstr rsi, voice_ch rdx)
;   void pl_voice_server(bot rdi, guild rsi, token cstr rdx, endpoint rcx)
;   void pl_send_gateway_join(gw rdi, guild rsi, channel rdx)  ; op 4
;
; internal: pl_thread(player*) — the worker loop
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern pg_malloc
extern pg_zalloc
extern pg_free
extern pg_strdup
extern pg_strlen
extern pg_log
extern pg_now_ms
extern pg_sleep_ms
extern buf_init
extern buf_free
extern buf_reset
extern buf_append
extern buf_append_ch
extern buf_append_str
extern buf_printf
extern queue_init
extern queue_destroy
extern q_push
extern q_take_next
extern q_peek
extern q_remove_at
extern q_shuffle
extern track_destroy
extern vc_create
extern vc_destroy
extern vc_connect
extern vc_disconnect
extern vc_pump
extern vc_send_audio
extern vc_send_speaking
extern vc_close
extern oe_create
extern oe_encode
extern oe_destroy
extern dec_open
extern dec_read
extern dec_close
extern dec_duration_ms
extern rest_perform
extern yt_player
extern yt_player_extract
extern arena_create
extern arena_destroy
extern json_parse
extern inter_update_now_playing
extern pthread_create
extern pthread_join
extern pthread_mutex_lock
extern pthread_mutex_unlock
extern pthread_attr_init
extern pthread_attr_setdetachstate
extern pthread_attr_destroy
extern pg_u64_to_dec
extern gw_send_json
extern pthread_mutex_unlock
extern pthread_attr_init
extern pthread_attr_setdetachstate
extern pthread_attr_destroy

%define PL_SLOTS        64
%define FRAME_SAMPLES   960
%define FRAME_MS        20
%define OPUS_BITRATE    128000
%define PCM_VOL_MAX     150

section .data
align 8
pl_table:    times PL_SLOTS dq 0
pl_registry_mutex: dq 0, 0

section .rodata
m_mod:    db "player", 0
i_start:  db "playback thread started for guild %s", 0
i_track:  db "playing [%s] %s", 0
i_trackend: db "track finished", 0
i_empty:  db "queue empty, idling", 0
w_noconn: db "voice not ready (guild %s), waiting", 0
w_open:   db "cannot open stream for %s", 0
e_thread: db "pthread_create failed", 0
e_oom:    db "player oom", 0
s_empty:  db "", 0

; gateway op4 payloads
j_join:   db `{"op":4,"d":{"guild_id":"%s","channel_id":"%s","self_mute":false,"self_deaf":true}}`, 0
j_leave:  db `{"op":4,"d":{"guild_id":"%s","channel_id":null,"self_mute":false,"self_deaf":false}}`, 0

section .text

; -----------------------------------------------------------------------------
; -----------------------------------------------------------------------------
; player* pl_find(guild_id rdi)
; -----------------------------------------------------------------------------
global pl_find
pl_find:
    push    rbp
    mov     rbp, rsp
    mov     rax, rdi
    and     eax, (PL_SLOTS - 1)
    lea     rcx, [pl_table]
    mov     rax, [rcx + rax*8]
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; player* pl_get_or_create(bot rdi, guild_id rsi, channel_id rdx)
; Frame: [rsp] player.  (K=4, sub 24)
; -----------------------------------------------------------------------------
global pl_get_or_create
pl_get_or_create:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 32
    mov     r12, rdi                ; bot
    mov     r13, rsi                ; guild
    mov     r14, rdx                ; channel
    ; lock registry
    lea     rdi, [pl_registry_mutex]
    call    pthread_mutex_lock
    mov     rax, r13
    and     eax, (PL_SLOTS - 1)
    lea     rcx, [pl_table]
    mov     rbx, [rcx + rax*8]
    test    rbx, rbx
    jnz     .have
    ; create
    mov     rdi, PLAYER_SIZE
    call    pg_zalloc
    test    rax, rax
    jz      .done_unlock
    mov     rbx, rax
    mov     [rbx + player.guild_id], r13
    mov     [rbx + player.channel_id], r14
    mov     [rbx + player.voice_ch], r14
    mov     [rbx + player.bot], r12
    mov     qword [rbx + player.volume], 100
    lea     rdi, [rbx + player.queue]
    call    queue_init
    mov     rax, r13
    and     eax, (PL_SLOTS - 1)
    lea     rcx, [pl_table]
    mov     [rcx + rax*8], rbx
.have:
    ; Refresh voice channel when an existing player is reused.
    test    r14, r14
    jz      .done_unlock
    mov     [rbx + player.voice_ch], r14
.done_unlock:
    lea     rdi, [pl_registry_mutex]
    call    pthread_mutex_unlock
    mov     rax, rbx
    add     rsp, 32
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; internal: pl_build_stream_url(player rdi, track rsi, buf_t* url rdx) -> 1/0
;   video keys resolve via /player; direct urls pass through.
; Frame: [rsp] player, [rsp+8] track, [rsp+16] url, [rsp+24] status,
;        [rsp+32] arena, [rsp+40..71] resp buf_t.
; (K=2, sub 72... 8+16+72=96 -> 0 mod 16 OK)
; -----------------------------------------------------------------------------
pl_build_stream_url:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 80
    mov     rbx, rdi
    mov     r12, rsi
    mov     [rsp + 16], rdx         ; url buf
    lea     rdi, [rsp + 40]
    call    buf_init
    ; direct url?
    mov     rax, [r12 + track_t.url]
    test    rax, rax
    jz      .video
    mov     rdi, [rsp + 16]
    call    buf_reset
    mov     rdi, [rsp + 16]
    mov     rsi, [r12 + track_t.url]
    call    buf_append_str
    mov     eax, 1
    jmp     .out
.video:
    ; yt_player under rest mutex
    mov     rdi, [rbx + player.bot]
    add     rdi, bot_ctx.rest_mutex
    call    pthread_mutex_lock
    mov     rax, [rbx + player.bot]
    mov     rdi, [rax + bot_ctx.rest]
    mov     rsi, [r12 + track_t.key]
    lea     rdx, [rsp + 40]
    call    yt_player
    mov     [rsp + 24], rax
    mov     rdi, [rbx + player.bot]
    add     rdi, bot_ctx.rest_mutex
    call    pthread_mutex_unlock
    cmp     qword [rsp + 24], 200
    jl      .fail
    cmp     qword [rsp + 24], 300
    jge     .fail
    call    arena_create
    mov     [rsp + 32], rax
    mov     rdi, rax
    mov     rsi, [rsp + 40 + buf_t.data]
    test    rsi, rsi
    jz      .fail_arena
    mov     rdx, [rsp + 40 + buf_t.len]
    call    json_parse
    test    rax, rax
    jz      .fail_arena
    ; extract url into the url buf; reuse title/dur slots as dummies
    mov     rdi, rax
    mov     rsi, [rsp + 16]
    lea     rdx, [rsp + 40]
    lea     rcx, [rsp + 24]
    ; NOTE: [rsp+40] now doubles as title buf (reset inside extract) —
    ; the response json is inside its arena; resetting the buf is safe.
    call    yt_player_extract
    mov     [rsp + 24], rax
    mov     rdi, [rsp + 32]
    call    arena_destroy
    cmp     qword [rsp + 24], 0
    jne     .fail
    ; NUL-terminate url
    mov     rdi, [rsp + 16]
    xor     esi, esi
    call    buf_append_ch
    cmp     qword [rsp + 16 + buf_t.len], 1
    jbe     .fail
    mov     eax, 1
    jmp     .out
.fail_arena:
    mov     rdi, [rsp + 32]
    call    arena_destroy
.fail:
    xor     eax, eax
.out:
    lea     rdi, [rsp + 40]
    call    buf_free
    add     rsp, 80
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; internal: pl_apply_volume(s16 pcm rdi, frames rsi, volume rdx)
;   scale = volume * 32768 / 100
; -----------------------------------------------------------------------------
pl_apply_volume:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdx
    cmp     rbx, 100
    jne     .scale
    ; fast path: unchanged
    jmp     .out
.scale:
    mov     rcx, rsi
    shl     rcx, 1                  ; samples (stereo)
    xor     r8, r8
.l:
    cmp     r8, rcx
    jae     .out
    movsx   rax, word [rdi + r8*2]
    imul    rax, rbx
    add     rax, 50
    mov     r9, 100
    cqo
    idiv    r9
    ; clamp
    cmp     rax, 32767
    jle     .hi_ok
    mov     eax, 32767
.hi_ok:
    cmp     rax, -32768
    jge     .lo_ok
    mov     eax, -32768
.lo_ok:
    mov     [rdi + r8*2], ax
    inc     r8
    jmp     .l
.out:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; internal: pl_play_track(player rdi, track rsi) — decode+send entire track.
; Returns when track done / skip / stop.  Blocking.
; Frame: [rsp] player, [rsp+8] track, [rsp+16] dec, [rsp+24] pcm,
;        [rsp+32] opus_out, [rsp+40] url buf_t(32 bytes at 40..71),
;        [rsp+72] frame_bytes, [rsp+80] next_ms, [rsp+88] i.
; (K=2, sub 96)
; -----------------------------------------------------------------------------
pl_play_track:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 96
    mov     rbx, rdi
    mov     r12, rsi
    lea     rdi, [rsp + 40]
    call    buf_init
    ; resolve stream url
    mov     rdi, rbx
    mov     rsi, r12
    lea     rdx, [rsp + 40]
    call    pl_build_stream_url
    test    eax, eax
    jz      .fail_open
    ; open decoder
    mov     rdi, [rsp + 40 + buf_t.data]
    call    dec_open
    test    rax, rax
    jz      .fail_open
    mov     [rsp + 16], rax
    ; pcm buffer 960*4
    mov     rdi, FRAME_SAMPLES * 4
    call    pg_malloc
    test    rax, rax
    jz      .fail_dec
    mov     [rsp + 24], rax
    ; opus out 4000
    mov     rdi, 4000
    call    pg_malloc
    test    rax, rax
    jz      .fail_pcm
    mov     [rsp + 32], rax
    ; encoder (create once per player)
    cmp     qword [rbx + player.enc], 0
    jne     .have_enc
    mov     edi, 48000
    mov     esi, 2
    mov     edx, OPUS_BITRATE
    call    oe_create
    mov     [rbx + player.enc], rax
.have_enc:
    cmp     qword [rbx + player.enc], 0
    je      .fail_opusout
    ; log
    mov     rdi, LOG_INFO
    lea     rsi, [m_mod]
    lea     rdx, [i_track]
    mov     rcx, [r12 + track_t.requester]
    mov     r8, [r12 + track_t.title]
    xor     r9d, r9d
    call    pg_log
    ; speaking on
    mov     rdi, [rbx + player.vc]
    test    rdi, rdi
    jz      .no_speak
    mov     esi, 1
    call    vc_send_speaking
.no_speak:
    ; update embed
    mov     rdi, rbx
    call    inter_update_now_playing
    ; pace loop
    call    pg_now_ms
    mov     [rsp + 80], rax
    add     rax, FRAME_MS
    mov     [rsp + 80], rax
    xor     r12d, r12d              ; frame index (reuse r12: track ptr saved at [rsp+8])
.floop:
    cmp     qword [rbx + player.stop], 0
    jne     .fdone
    cmp     qword [rbx + player.skip_flag], 0
    jne     .fdone
    ; paused?  keep pumping but send nothing
    cmp     qword [rbx + player.playing], 2
    jne     .not_paused
    mov     rdi, [rbx + player.vc]
    test    rdi, rdi
    jz      .no_pump
    mov     esi, 40
    call    vc_pump
.no_pump:
    mov     rdi, 40
    call    pg_sleep_ms
    call    pg_now_ms
    add     qword [rsp + 80], FRAME_MS
    jmp     .floop
.not_paused:
    mov     qword [rbx + player.playing], 1
    ; read 960 frames
    mov     rdi, [rsp + 16]
    mov     rsi, [rsp + 24]
    mov     rdx, FRAME_SAMPLES
    call    dec_read
    cmp     rax, 0
    jle     .fdone
    mov     rcx, rax                ; frames read
    ; volume
    mov     rdi, [rsp + 24]
    mov     rsi, rcx
    mov     rdx, [rbx + player.volume]
    call    pl_apply_volume
    ; encode (pad partial frames with silence: opus needs exactly 960)
    mov     rdi, [rbx + player.enc]
    mov     rsi, [rsp + 24]
    mov     rdx, FRAME_SAMPLES
    mov     rcx, [rsp + 32]
    mov     r8d, 4000
    call    oe_encode
    cmp     rax, 0
    jle     .fskip
    ; send
    mov     rdi, [rbx + player.vc]
    test    rdi, rdi
    jz      .fskip
    mov     rsi, [rsp + 32]
    mov     rdx, rax
    call    vc_send_audio
.fskip:
    ; pump ws quickly (non-blocking)
    mov     rdi, [rbx + player.vc]
    test    rdi, rdi
    jz      .nopump
    xor     esi, esi
    call    vc_pump
    test    eax, eax
    js      .conn_lost
.nopump:
    ; pace
    call    pg_now_ms
    mov     rcx, [rsp + 80]
    cmp     rax, rcx
    jge     .no_sleep
    mov     rdi, rcx
    sub     rdi, rax
    call    pg_sleep_ms
.no_sleep:
    add     qword [rsp + 80], FRAME_MS
    jmp     .floop
.fdone:
    xor     eax, eax
    jmp     .cleanup
.conn_lost:
    mov     eax, -1
.cleanup:
    ; speaking off (double push keeps the call 16-aligned)
    push    rax
    push    rax
    mov     rdi, [rbx + player.vc]
    test    rdi, rdi
    jz      .nsp
    xor     esi, esi
    call    vc_send_speaking
.nsp:
    pop     rax
    pop     rax
    mov     rdi, [rsp + 24]
    test    rdi, rdi
    jz      .n1
    call    pg_free
.n1:
    mov     rdi, [rsp + 32]
    test    rdi, rdi
    jz      .n2
    call    pg_free
.n2:
    cmp     qword [rsp + 16], 0
    je      .n3
    mov     rdi, [rsp + 16]
    call    dec_close
.n3:
    lea     rdi, [rsp + 40]
    call    buf_free
    add     rsp, 96
    pop     r12
    pop     rbx
    pop     rbp
    ret
.fail_opusout:
.fail_pcm:
    mov     rdi, [rsp + 24]
    test    rdi, rdi
    jz      .fp2
    call    pg_free
.fp2:
.fail_dec:
    cmp     qword [rsp + 16], 0
    je      .fp3
    mov     rdi, [rsp + 16]
    call    dec_close
.fp3:
.fail_open:
    mov     rdi, LOG_WARN
    lea     rsi, [m_mod]
    lea     rdx, [w_open]
    mov     rcx, [r12 + track_t.title]
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    lea     rdi, [rsp + 40]
    call    buf_free
    add     rsp, 96
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void* pl_thread(player rdi)
; Frame: [rsp] player, [rsp+8] backoff.  (K=2, sub 24)
; -----------------------------------------------------------------------------
pl_thread:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 32
    mov     rbx, rdi
    mov     qword [rsp + 8], 1000
.loop:
    cmp     qword [rbx + player.stop], 0
    jne     .done
    ; connection state machine
    mov     r12, [rbx + player.vc]
    test    r12, r12
    jz      .idle
    ; need session/token?
    cmp     qword [r12 + voice_conn.session_id], 0
    je      .idle
    cmp     qword [r12 + voice_conn.token], 0
    je      .idle
    ; connected?
    cmp     qword [r12 + voice_conn.t], 0
    jne     .up
    ; (re)connect
    mov     rdi, r12
    call    vc_connect
    test    eax, eax
    jnz     .backoff
    mov     qword [rsp + 8], 1000
    jmp     .loop
.up:
    ; ready?
    cmp     qword [r12 + voice_conn.state], VC_ST_READY
    je      .play
    ; pump while connecting
    mov     rdi, r12
    mov     esi, 250
    call    vc_pump
    test    eax, eax
    jns     .loop
    ; lost
    mov     rdi, r12
    call    vc_disconnect
    jmp     .backoff
.play:
    ; current track?
    cmp     qword [rbx + player.current], 0
    jne     .have_current
    ; next from queue (loop modes)
    lea     rdi, [rbx + player.queue]
    call    q_take_next
    test    rax, rax
    jz      .idle
    ; loop-queue: push back later at end — handled on finish below
    mov     [rbx + player.current], rax
    mov     qword [rbx + player.playing], 1
    call    pg_now_ms
    mov     [rbx + player.started_ms], rax
.have_current:
    ; skip flag consumed at track start
    cmp     qword [rbx + player.skip_flag], 0
    je      .no_skip
    mov     qword [rbx + player.skip_flag], 0
.no_skip:
    mov     rdi, rbx
    mov     rsi, [rbx + player.current]
    call    pl_play_track
    ; track done (or skip/stop)
    mov     rax, [rbx + player.queue + queue_t.loop]
    cmp     rax, LOOP_TRACK
    jne     .not_track_loop
    ; repeat same track
    jmp     .loopkeep
.not_track_loop:
    cmp     rax, LOOP_QUEUE
    jne     .advance
    ; push current to tail
    mov     rdi, [rbx + player.current]
    test    rdi, rdi
    jz      .advance
    ; detach: track stays current until replaced; simple approach: requeue
    ; by pushing the same pointer then clearing current.
    push    qword [rbx + player.current]
    mov     rdi, rbx
    lea     rsi, [rbx + player.queue]
    mov     rdi, rsi
    pop     rsi
    call    q_push
    mov     qword [rbx + player.current], 0
    jmp     .loop
.advance:
    mov     rdi, [rbx + player.current]
    test    rdi, rdi
    jz      .adv2
    call    track_destroy
.adv2:
    mov     qword [rbx + player.current], 0
.loopkeep:
    jmp     .loop
.idle:
    ; nothing to do — poll slowly (and pump if connected)
    mov     rax, [rbx + player.vc]
    test    rax, rax
    jz      .idle_sleep
    cmp     qword [rax + voice_conn.t], 0
    je      .idle_sleep
    mov     rdi, rax
    mov     esi, 250
    call    vc_pump
.idle_sleep:
    mov     rdi, 250
    call    pg_sleep_ms
    jmp     .loop
.backoff:
    mov     rdi, [rsp + 8]
    call    pg_sleep_ms
    mov     rax, [rsp + 8]
    shl     rax, 1
    cmp     rax, 15000
    jbe     .bok
    mov     eax, 15000
.bok:
    mov     [rsp + 8], rax
    jmp     .loop
.done:
    ; teardown voice
    mov     rdi, [rbx + player.vc]
    test    rdi, rdi
    jz      .no_vc
    mov     rdi, [rbx + player.vc]
    call    vc_close
.no_vc:
    xor     eax, eax
    add     rsp, 32
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i32 pl_start(player rdi)
; -----------------------------------------------------------------------------
global pl_start
pl_start:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 24
    mov     rbx, rdi
    cmp     qword [rbx + player.thread], 0
    jne     .already
    mov     qword [rbx + player.stop], 0
    mov     rdi, rbx
    lea     rsi, [pl_thread]
    call    spawn_detached
    test    eax, eax
    jnz     .fail
    ; thread id saved by spawn_detached into player.thread
.already:
    xor     eax, eax
    jmp     .out
.fail:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_thread]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    mov     eax, -1
.out:
    add     rsp, 24
    pop     rbx
    pop     rbp
    ret

; internal: spawn_detached(player rdi, fn rsi) -> 0/-1
;   pthread_create with detached attr; stores tid in player->thread.
spawn_detached:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 80
    mov     rbx, rdi
    mov     r12, rsi
    ; attr (56 bytes at [rsp])
    lea     rdi, [rsp]
    call    pthread_attr_init
    lea     rdi, [rsp]
    mov     esi, 1                  ; PTHREAD_CREATE_DETACHED
    call    pthread_attr_setdetachstate
    lea     rdi, [rbx + player.thread]
    lea     rsi, [rsp]
    mov     rdx, r12
    mov     rcx, rbx
    call    pthread_create
    lea     rdi, [rsp]
    call    pthread_attr_destroy
    test    eax, eax
    jnz     .fail
    xor     eax, eax
    jmp     .out
.fail:
    mov     eax, -1
.out:
    add     rsp, 80
    pop     r12
    pop     rbx
    pop     rbp
    ret

; pthread helpers (aliases to keep nasm happy about extern names)

; -----------------------------------------------------------------------------
; void pl_enqueue(player rdi, track rsi)
; -----------------------------------------------------------------------------
global pl_enqueue
pl_enqueue:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    lea     rdi, [rbx + player.queue]
    call    q_push
    mov     rdi, rbx
    call    pl_start
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void pl_set_voice_session(guild rdi, session rsi, voice_ch rdx)
; -----------------------------------------------------------------------------
global pl_set_voice_session
pl_set_voice_session:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 8
    mov     rbx, rdi                ; guild
    mov     r12, rsi                ; session ID
    mov     r13, rdx                ; voice channel ID
    call    pl_find
    test    rax, rax
    jz      .out
    mov     rbx, rax                ; player*

    ; Always retain the session on the player. VOICE_STATE_UPDATE may
    ; arrive before VOICE_SERVER_UPDATE creates the voice connection.
    mov     rdi, [rbx + player.session_id]
    test    rdi, rdi
    jz      .save_player_session
    call    pg_free
.save_player_session:
    mov     rdi, r12
    call    pg_strdup
    mov     [rbx + player.session_id], rax
    mov     [rbx + player.voice_ch], r13

    ; If the voice connection already exists, update it immediately.
    mov     rax, [rbx + player.vc]
    test    rax, rax
    jz      .out
    mov     rdi, [rax + voice_conn.session_id]
    test    rdi, rdi
    jz      .save_vc_session
    call    pg_free
.save_vc_session:
    mov     rdi, r12
    call    pg_strdup
    mov     rcx, [rbx + player.vc]
    mov     [rcx + voice_conn.session_id], rax
    mov     [rcx + voice_conn.channel_id], r13
.out:
    add     rsp, 8
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void pl_voice_server(bot rdi, guild rsi, token rdx, endpoint rcx)
; Frame: [rsp] bot, [rsp+8] guild, [rsp+16] token, [rsp+24] endpoint.
; (K=2, sub 32)
; -----------------------------------------------------------------------------
global pl_voice_server
pl_voice_server:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 32
    mov     [rsp], rdi
    mov     [rsp + 8], rsi
    mov     [rsp + 16], rdx
    mov     [rsp + 24], rcx
    ; find or create player (channel from db default; use 0 then fix)
    mov     rdi, [rsp]
    mov     rsi, [rsp + 8]
    xor     edx, edx
    call    pl_get_or_create
    test    rax, rax
    jz      .out
    mov     rbx, rax
    ; vc exists?
    cmp     qword [rbx + player.vc], 0
    jne     .have_vc
    ; user id from bot
    mov     rax, [rsp]
    mov     rdx, [rax + bot_ctx.bot_user_id]
    test    rdx, rdx
    jz      .out
    mov     rdi, [rsp + 8]
    xor     rsi, rsi
    ; vc_create(guild, channel=0, user)
    mov     rdi, [rsp + 8]
    mov     rsi, [rbx + player.voice_ch]
    call    vc_create
    test    rax, rax
    jz      .out
    mov     [rbx + player.vc], rax

    ; A session may have arrived before VOICE_SERVER_UPDATE.
    mov     rax, [rbx + player.session_id]
    test    rax, rax
    jz      .have_vc
    mov     rdi, rax
    call    pg_strdup
    mov     rcx, [rbx + player.vc]
    mov     [rcx + voice_conn.session_id], rax
    mov     rax, [rbx + player.voice_ch]
    mov     rcx, [rbx + player.vc]
    mov     [rcx + voice_conn.channel_id], rax
.have_vc:
    ; set token + endpoint
    mov     rax, [rbx + player.vc]
    mov     rdi, [rax + voice_conn.token]
    test    rdi, rdi
    jz      .tok_free
    call    pg_free
.tok_free:
    mov     rax, [rbx + player.vc]
    mov     rdi, [rsp + 16]
    call    pg_strdup
    mov     rcx, [rbx + player.vc]
    mov     [rcx + voice_conn.token], rax
    mov     rax, [rbx + player.vc]
    mov     rdi, [rax + voice_conn.endpoint]
    test    rdi, rdi
    jz      .ep_free
    call    pg_free
.ep_free:
    mov     rax, [rbx + player.vc]
    mov     rdi, [rsp + 24]
    call    pg_strdup
    mov     rcx, [rbx + player.vc]
    mov     [rcx + voice_conn.endpoint], rax
    ; strip port from endpoint if present (":443")? keep host only up to ':'
    mov     rax, [rbx + player.vc]
    mov     rdi, [rax + voice_conn.endpoint]
    call    strip_port
    ; start thread
    mov     rdi, rbx
    call    pl_start
.out:
    add     rsp, 32
    pop     r12
    pop     rbx
    pop     rbp
    ret

; internal: dec_str_u64(cstr rdi) -> u64
dec_str_u64:
    push    rbp
    mov     rbp, rsp
    xor     rax, rax
    xor     rcx, rcx
.l:
    movzx   edx, byte [rdi + rcx]
    cmp     dl, '0'
    jb      .d
    cmp     dl, '9'
    ja      .d
    imul    rax, rax, 10
    sub     edx, '0'
    add     rax, rdx
    inc     rcx
    jmp     .l
.d:
    pop     rbp
    ret

; internal: strip_port(cstr rdi) — truncate at ':' in place
strip_port:
    push    rbp
    mov     rbp, rsp
    xor     rcx, rcx
.l:
    movzx   eax, byte [rdi + rcx]
    test    al, al
    jz      .d
    cmp     al, ':'
    je      .cut
    inc     rcx
    jmp     .l
.cut:
    mov     byte [rdi + rcx], 0
.d:
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void pl_send_gateway_join(gw rdi, guild rsi, channel rdx)
;   Sends main-gateway op 4 (voice state update).
; Frame: [rsp] guild buf(32), [rsp+32] channel buf(32), [rsp+64] payload buf.
; (K=3, sub 72... need rsp%16=0 at calls: 8+24+72=104 -> 8; fix with 80)
; -----------------------------------------------------------------------------
global pl_send_gateway_join
pl_send_gateway_join:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 88
    mov     rbx, rdi                ; gw
    mov     r12, rsi                ; guild
    mov     r13, rdx                ; channel
    lea     rdi, [rsp]
    call    buf_init
    lea     rdi, [rsp + 32]
    call    buf_init
    lea     rdi, [rsp + 64]
    call    buf_init
    lea     rdi, [rsp]
    mov     rsi, r12
    call    pg_u64_to_dec_buf
    lea     rdi, [rsp + 32]
    mov     rsi, r13
    call    pg_u64_to_dec_buf
    lea     rdi, [rsp]
    xor     esi, esi
    call    buf_append_ch
    lea     rdi, [rsp + 32]
    xor     esi, esi
    call    buf_append_ch
    lea     rdi, [rsp + 64]
    lea     rsi, [j_join]
    mov     rdx, [rsp + buf_t.data]
    mov     rcx, [rsp + 32 + buf_t.data]
    call    buf_printf
    lea     rdi, [rsp + 64]
    xor     esi, esi
    call    buf_append_ch
    ; send via gw
    mov     rdi, rbx
    mov     rsi, [rsp + 64 + buf_t.data]
    call    gw_send_json
    ; cleanup
    lea     rdi, [rsp]
    call    buf_free
    lea     rdi, [rsp + 32]
    call    buf_free
    lea     rdi, [rsp + 64]
    call    buf_free
    add     rsp, 88
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

global pl_send_gateway_leave
pl_send_gateway_leave:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 48
    mov     rbx, rdi                ; gw
    mov     r12, rsi                ; guild
    lea     rdi, [rsp]
    call    buf_init
    lea     rdi, [rsp + 32]
    call    buf_init
    lea     rdi, [rsp]
    mov     rsi, r12
    call    pg_u64_to_dec_buf
    lea     rdi, [rsp]
    xor     esi, esi
    call    buf_append_ch
    lea     rdi, [rsp + 32]
    lea     rsi, [j_leave]
    mov     rdx, [rsp + buf_t.data]
    call    buf_printf
    lea     rdi, [rsp + 32]
    xor     esi, esi
    call    buf_append_ch
    mov     rdi, rbx
    mov     rsi, [rsp + 32 + buf_t.data]
    call    gw_send_json
    lea     rdi, [rsp]
    call    buf_free
    lea     rdi, [rsp + 32]
    call    buf_free
    add     rsp, 48
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void pl_destroy(guild_id rdi) — stop thread, free player (registry remove)
; Frame: [rsp] player.  (K=3, sub 24)
; -----------------------------------------------------------------------------
global pl_destroy
pl_destroy:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 24
    mov     rbx, rdi
    lea     rdi, [pl_registry_mutex]
    call    pthread_mutex_lock
    call    pl_find
    test    rax, rax
    jz      .none
    mov     r12, rax
    ; remove from table
    mov     rax, [r12 + player.guild_id]
    and     eax, (PL_SLOTS - 1)
    lea     rcx, [pl_table]
    mov     qword [rcx + rax*8], 0
    ; stop thread
    mov     qword [r12 + player.stop], 1
    lea     rdi, [pl_registry_mutex]
    call    pthread_mutex_unlock
    ; wait for thread via join if running (detached: sleep-wait)
    mov     rcx, 100
.wait:
    test    rcx, rcx
    jz      .freed
    cmp     qword [r12 + player.thread], 0
    je      .freed
    mov     rdi, 100
    call    pg_sleep_ms
    dec     rcx
    jmp     .wait
.freed:
    ; free current + queue
    mov     rdi, [r12 + player.current]
    test    rdi, rdi
    jz      .nc
    call    track_destroy
.nc:
    lea     rdi, [r12 + player.queue]
    call    queue_destroy
    mov     rax, [r12 + player.enc]
    test    rax, rax
    jz      .ne
    mov     rdi, rax
    call    oe_destroy
.ne:
    mov     rax, [r12 + player.vc]
    test    rax, rax
    jz      .nv
    mov     rdi, rax
    call    vc_destroy
.nv:
    mov     rdi, r12
    call    pg_free
    jmp     .out
.none:
    lea     rdi, [pl_registry_mutex]
    call    pthread_mutex_unlock
.out:
    add     rsp, 24
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; internal: pg_u64_to_dec_buf(buf rdi, value rsi) — u64 pg_u64_to_dec(v, out)
pg_u64_to_dec_buf:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 32
    mov     rbx, rdi                ; buf
    mov     r12, rsi                ; value
    lea     rsi, [rsp]              ; out (>= 20B)
    mov     rdi, r12
    call    pg_u64_to_dec
    ; append rax chars from [rsp] to buf
    mov     rdi, rbx
    lea     rsi, [rsp]
    mov     rdx, rax
    call    buf_append
    add     rsp, 32
    pop     r12
    pop     rbx
    pop     rbp
    ret
