; -----------------------------------------------------------------------------
; main.asm — PG entry point: config, db, rest, shards, signals, shutdown.
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern pg_config_load
extern pg_config_last_error
extern pg_config_free
extern pg_log_init
extern pg_log
extern pg_malloc
extern pg_zalloc
extern pg_free
extern pg_strdup
extern pg_strlen
extern buf_init
extern buf_free
extern buf_reset
extern buf_append
extern buf_append_str
extern buf_printf
extern buf_append_ch
extern db_open
extern db_close
extern db_migrate
extern rest_create
extern rest_destroy
extern rest_get
extern gw_run_loop
extern gw_create
extern gw_destroy
extern shard_ids_expand
extern shard_count_from_json
extern shard_concurrency_from_json
extern shard_spawn_all
extern shard_join_all
extern shard_stop_all
extern json_parse
extern json_obj_get
extern json_get_str
extern json_get_u64
extern arena_create
extern arena_destroy
extern inter_register_commands
extern inter_handle
extern pl_set_voice_session
extern pl_voice_server
extern pl_destroy
extern dec_duration_ms
extern exit
extern pthread_mutex_init

%define SYS_rt_sigaction  13
%define SA_RESTORER       0x04000000
%define SIGINT            2
%define SIGTERM           15

%define REST_BASE_DEFAULT  "https://discord.com/api/v10"
%define GW_URL_DEFAULT     "wss://gateway.discord.gg/?v=10&encoding=json"

section .data
align 8
g_bot:      dq 0
g_stop:     dq 0
g_ids:      times PG_SHARD_MAX dq 0

section .rodata
m_mod:     db "main", 0
msg_vs_received: db "VOICE_STATE_UPDATE received", 0
i_boot:    db "pg starting (config: db=%s, shards=%u)", 0
i_shards:  db "launching %u shard(s), concurrency %u", 0
i_ready_ev: db "bot user id %s", 0
i_stopping: db "shutting down on signal", 0
i_stopped: db "all shards stopped, bye", 0
e_cfg:     db "configuration error: %s", 0
e_db:      db "cannot open database", 0
e_rest:    db "cannot create rest client", 0
e_gwb:     db "gateway/bot lookup failed; defaulting to 1 shard", 0

k_shards:  db "shards", 0
k_ssl:     db "session_start_limit", 0
k_url:     db "url", 0
k_user:    db "user", 0
k_id:      db "id", 0
k_token:   db "token", 0
k_guild:   db "guild_id", 0
k_ep:      db "endpoint", 0
k_chan:    db "channel_id", 0
k_sid:     db "session_id", 0
k_uid:     db "user_id", 0

ev_ready:  db "READY", 0
ev_inter:  db "INTERACTION_CREATE", 0
ev_vs:     db "VOICE_STATE_UPDATE", 0
ev_vserv:  db "VOICE_SERVER_UPDATE", 0

section .bss
alignb 16
cfg:       resq 16                   ; pg_config
bot:       resq 12                   ; bot_ctx
gb_resp:   resq 4

section .text

; -----------------------------------------------------------------------------
; internal: dec_str_u64(cstr rdi) -> u64
; -----------------------------------------------------------------------------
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

; internal: streq(rdi, rsi) -> 1/0
streq:
    push    rbp
    mov     rbp, rsp
    xor     rcx, rcx
.l:
    movzx   eax, byte [rdi + rcx]
    movzx   edx, byte [rsi + rcx]
    cmp     al, dl
    jne     .no
    test    al, al
    jz      .yes
    inc     rcx
    jmp     .l
.no:
    xor     eax, eax
    pop     rbp
    ret
.yes:
    mov     eax, 1
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; signal handler (int sig rdi) — stop shards
; -----------------------------------------------------------------------------
sig_handler:
    mov     qword [rel g_stop], 1
    call    shard_stop_all
    ret

sig_setup:
    push    rbp
    mov     rbp, rsp
    sub     rsp, 48
    lea     rax, [sig_handler]
    mov     [rsp], rax
    mov     qword [rsp + 8], SA_RESTORER
    lea     rax, [sig_restorer]
    mov     [rsp + 16], rax
    mov     qword [rsp + 24], 0
    mov     edi, SIGINT
    lea     rsi, [rsp]
    xor     edx, edx
    mov     r10d, 8
    mov     eax, SYS_rt_sigaction
    syscall
    mov     edi, SIGTERM
    lea     rsi, [rsp]
    xor     edx, edx
    mov     r10d, 8
    mov     eax, SYS_rt_sigaction
    syscall
    add     rsp, 48
    pop     rbp
    ret

sig_restorer:
    mov     eax, 15                  ; SYS_rt_sigreturn
    syscall

; -----------------------------------------------------------------------------
; dispatch callback: bot_on_dispatch(gw rdi, type rsi, d rdx)
; Frame: [rsp] gw, [rsp+8] type, [rsp+16] d, [rsp+24] bot.
; (K=3, sub 32)
; -----------------------------------------------------------------------------
bot_on_dispatch:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 40
    mov     [rsp], rdi
    mov     [rsp + 8], rsi
    mov     [rsp + 16], rdx
    mov     rax, [rel g_bot]
    mov     [rsp + 24], rax
    test    rsi, rsi
    jz      .out
    ; READY -> capture bot user id
    lea     rdi, [ev_ready]
    mov     rsi, [rsp + 8]
    call    streq_checked
    test    eax, eax
    jz      .not_ready
    mov     rdi, [rsp + 16]
    lea     rsi, [k_user]
    call    json_obj_get
    mov     rdi, rax
    lea     rsi, [k_id]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    test    rax, rax
    jz      .out
    mov     r12, rax
    mov     rdi, rax
    call    dec_str_u64
    mov     rcx, [rsp + 24]
    mov     [rcx + bot_ctx.bot_user_id], rax
    ; also stash a copy of the string (dave uses str)
    mov     rdi, r12
    call    pg_strdup
    mov     r13, rax
    ; bot_user_id field is u64 — keep string in app_id? no.  Store str in
    ; a global for vc use... simplest: g_bot_user_str
    mov     [rel g_bot_user_str], r13

    ; READY provides the bot user ID, which is also the application ID.
    ; Register commands once, after the identity has been received.
    mov     rcx, [rsp + 24]
    cmp     qword [rcx + bot_ctx.app_id], 0
    jne     .ready_commands_done
    mov     [rcx + bot_ctx.app_id], r13
    mov     rdi, rcx
    call    inter_register_commands
.ready_commands_done:
    jmp     .out
.not_ready:
    lea     rdi, [ev_inter]
    mov     rsi, [rsp + 8]
    call    streq_checked
    test    eax, eax
    jz      .not_inter
    mov     rdi, [rsp + 24]
    mov     rsi, [rsp]
    mov     rdx, [rsp + 16]
    call    inter_handle
    jmp     .out
.not_inter:
    lea     rdi, [ev_vserv]
    mov     rsi, [rsp + 8]
    call    streq_checked
    test    eax, eax
    jz      .not_vserv
    ; VOICE_SERVER_UPDATE: token, guild_id, endpoint
    mov     rdi, [rsp + 16]
    lea     rsi, [k_guild]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    test    rax, rax
    jz      .out
    mov     rdi, rax
    call    dec_str_u64
    mov     r12, rax
    mov     rdi, [rsp + 16]
    lea     rsi, [k_token]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    mov     r13, rax
    mov     rdi, [rsp + 16]
    lea     rsi, [k_ep]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    test    rax, rax
    jz      .out
    test    r13, r13
    jz      .out
    mov     rdi, [rsp + 24]
    mov     rsi, r12
    mov     rdx, r13
    mov     rcx, rax
    call    pl_voice_server
    jmp     .out
.not_vserv:
    lea     rdi, [ev_vs]
    mov     rsi, [rsp + 8]
    call    streq_checked
    test    eax, eax
    jz      .out

    ; Temporary diagnostic: confirm gateway voice-state events arrive.
    mov     rdi, LOG_INFO
    lea     rsi, [m_mod]
    lea     rdx, [msg_vs_received]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log

    ; Cache voice state for every user: guild_id, user_id, channel_id.
    mov     rdi, [rsp + 16]
    lea     rsi, [k_uid]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    test    rax, rax
    jz      .out
    mov     rdi, rax
    call    dec_str_u64
    mov     r12, rax

    mov     rdi, [rsp + 16]
    lea     rsi, [k_guild]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    test    rax, rax
    jz      .out
    mov     rdi, rax
    call    dec_str_u64
    mov     r13, rax
    test    r13, r13
    jz      .out

    ; channel_id is null when the user leaves voice.
    mov     rdi, [rsp + 16]
    lea     rsi, [k_chan]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    test    rax, rax
    jz      .cache_channel_none
    mov     rdi, rax
    call    dec_str_u64
    jmp     .cache_channel_ready
.cache_channel_none:
    xor     eax, eax
.cache_channel_ready:
    mov     rdi, r13
    mov     rsi, r12
    mov     rdx, rax
    call    bot_voice_update

    ; Existing bot voice-session handling follows.
    mov     rdi, [rsp + 16]
    lea     rsi, [k_uid]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    test    rax, rax
    jz      .out
    mov     rdi, rax
    call    dec_str_u64
    mov     rcx, [rsp + 24]
    cmp     rax, [rcx + bot_ctx.bot_user_id]
    jne     .out
    mov     rdi, [rsp + 16]
    lea     rsi, [k_uid]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    test    rax, rax
    jz      .out
    mov     rdi, rax
    call    dec_str_u64
    mov     rcx, [rsp + 24]
    cmp     rax, [rcx + bot_ctx.bot_user_id]
    jne     .out
    ; guild
    mov     rdi, [rsp + 16]
    lea     rsi, [k_guild]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    test    rax, rax
    jz      .out
    mov     rdi, rax
    call    dec_str_u64
    mov     r12, rax
    ; session id
    mov     rdi, [rsp + 16]
    lea     rsi, [k_sid]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    test    rax, rax
    jz      .out
    mov     r13, rax
    ; channel
    mov     rdi, [rsp + 16]
    lea     rsi, [k_chan]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    test    rax, rax
    jz      .out
    mov     rdi, rax
    call    dec_str_u64
    mov     rdi, r12
    mov     rsi, r13
    mov     rdx, rax
    call    pl_set_voice_session
.out:
    add     rsp, 40
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; bot_voice_update(guild rdi, user rsi, channel rdx)
; Fixed-size 256-entry cache. channel=0 means not connected.
global bot_voice_update
bot_voice_update:
    push    r12
    mov     r8, rdi
    mov     r9, rsi
    mov     r10, rdx
    lea     r11, [rel g_voice_cache]
    xor     ecx, ecx
    xor     r12d, r12d           ; first empty slot, or -1

.voice_scan:
    cmp     ecx, 256
    jae     .voice_full
    mov     rax, rcx
    imul    rax, 24
    cmp     qword [r11 + rax], r8
    jne     .voice_empty_check
    cmp     qword [r11 + rax + 8], r9
    je      .voice_store
.voice_empty_check:
    cmp     qword [r11 + rax], 0
    jne     .voice_next
    cmp     r12d, 0
    jne     .voice_next
    mov     r12d, ecx
.voice_next:
    inc     ecx
    jmp     .voice_scan

.voice_full:
    test    r12d, r12d
    jnz     .voice_use_empty
    ; Cache full: replace a deterministic slot.
    mov     rcx, r8
    xor     rcx, r9
    and     ecx, 255
    jmp     .voice_store
.voice_use_empty:
    mov     ecx, r12d
.voice_store:
    mov     rax, rcx
    imul    rax, 24
    mov     [r11 + rax], r8
    mov     [r11 + rax + 8], r9
    mov     [r11 + rax + 16], r10
    pop     r12
    ret

; bot_voice_lookup(guild rdi, user rsi) -> channel rax
global bot_voice_lookup
bot_voice_lookup:
    mov     r8, rdi
    mov     r9, rsi
    lea     r10, [rel g_voice_cache]
    xor     ecx, ecx
.lookup_loop:
    cmp     ecx, 256
    jae     .lookup_none
    mov     rdx, rcx
    imul    rdx, 24
    cmp     qword [r10 + rdx], r8
    jne     .lookup_next
    cmp     qword [r10 + rdx + 8], r9
    jne     .lookup_next
    mov     rax, [r10 + rdx + 16]
    ret
.lookup_next:
    inc     ecx
    jmp     .lookup_loop
.lookup_none:
    xor     eax, eax
    ret

; streq_checked(literal rdi, type rsi) -> 1/0
streq_checked:
    push    rbp
    mov     rbp, rsp
    sub     rsp, 16
    test    rsi, rsi
    jz      .no
    call    streq
    jmp     .out
.no:
    xor     eax, eax
.out:
    add     rsp, 16
    pop     rbp
    ret

section .bss
alignb 16
g_bot_user_str: resq 1
cfgp:    resq 1
g_voice_cache: resq 768        ; 256 entries: guild, user, voice channel

section .text
; -----------------------------------------------------------------------------
; main(argc rdi, argv rsi)
; -----------------------------------------------------------------------------
global main
main:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 56

    ; ---- config ----
    call    pg_config_load
    test    rax, rax
    jnz     .cfg_ok
    call    pg_config_last_error
    mov     rcx, rax
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_cfg]
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    mov     eax, EXIT_CONFIG
    jmp     .exit_now
.cfg_ok:
    mov     [rel cfgp], rax
    ; copy struct into local cfg bss (16 qwords)
    mov     rsi, rax
    lea     rdi, [cfg]
    mov     ecx, 16
.cp:
    mov     rax, [rsi]
    mov     [rdi], rax
    add     rsi, 8
    add     rdi, 8
    dec     ecx
    jnz     .cp
    mov     edi, 2                   ; INFO (overridden by config)
    mov     rax, cfg
    mov     rax, [cfg + pg_config.log_level]
    mov     edi, eax
    call    pg_log_init
    ; ---- db ----
    mov     rdi, [cfg + pg_config.db_path]
    lea     rsi, [bot + bot_ctx.db]
    call    db_open
    test    eax, eax
    js      .db_fail
    mov     rdi, [bot + bot_ctx.db]
    call    db_migrate
    ; ---- rest ----
    mov     rdi, [cfg + pg_config.token]
    lea     rsi, [s_base]
    call    rest_create
    test    rax, rax
    jz      .rest_fail
    mov     [bot + bot_ctx.rest], rax
    ; ---- bot ctx ----
    mov     rax, cfg
    mov     [bot + bot_ctx.cfg], rax
    mov qword [rel g_bot], bot
    ; init rest mutex
    lea     rdi, [bot + bot_ctx.rest_mutex]
    xor     esi, esi
    call    pthread_mutex_init
    ; signals
    call    sig_setup
    ; ---- shard plan ----
    lea     rdi, [gb_resp]
    call    buf_init
    mov     rax, [cfg + pg_config.shard_count]
    mov     r13, rax                ; shard count (may be 0 = auto)
    mov     r14, 1                  ; concurrency default
    cmp     rax, 0
    jne     .have_count
    ; auto: GET /gateway/bot
    mov     rdi, [bot + bot_ctx.rest]
    lea     rsi, [p_gwb]
    lea     rdx, [gb_resp]
    call    rest_get
    cmp     rax, 200
    jl      .gwb_fail
    cmp     rax, 300
    jge     .gwb_fail
    call    arena_create
    mov     r12, rax
    mov     rdi, r12
    mov     rsi, [gb_resp + buf_t.data]
    test    rsi, rsi
    jz      .gwb_bad
    mov     rdx, [gb_resp + buf_t.len]
    call    json_parse
    test    rax, rax
    jz      .gwb_bad
    mov     r15, rax
    mov     rdi, rax
    mov     esi, 1
    call    shard_count_from_json
    mov     r13, rax
    mov     rdi, r15
    mov     esi, 1
    call    shard_concurrency_from_json
    mov     r14, rax
    mov     rdi, r12
    call    arena_destroy
    jmp     .have_count
.gwb_bad:
    mov     rdi, r12
    call    arena_destroy
.gwb_fail:
    mov     rdi, LOG_WARN
    lea     rsi, [m_mod]
    lea     rdx, [e_gwb]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    mov     r13, 1
    mov     r14, 1
.have_count:
    test    r13, r13
    jnz     .count_ok
    mov     r13, 1
.count_ok:
    ; expand ids: shard_ids_expand(count, subset, subset_n, out, out_max)
    mov     rdi, r13                ; count
    mov     rax, [cfg + pg_config.shard_ids]
    mov     rsi, rax                ; subset (NULL = all)
    mov     rax, [cfg + pg_config.shard_id_count]
    mov     rdx, rax                ; subset_n
    lea     rcx, [g_ids]
    mov     r8, PG_SHARD_MAX
    call    shard_ids_expand
    mov     r15, rax                ; number of shard ids to run
    ; log
    mov     rdi, LOG_INFO
    lea     rsi, [m_mod]
    lea     rdx, [i_boot]
    mov     rcx, [cfg + pg_config.db_path]
    mov     r8, r13
    xor     r9d, r9d
    call    pg_log
    mov     rdi, LOG_INFO
    lea     rsi, [m_mod]
    lea     rdx, [i_shards]
    mov     rcx, r15
    mov     r8, r14
    xor     r9d, r9d
    call    pg_log
    ; spawn
    mov     rdi, cfg
    mov     rsi, r13
    lea     rdx, [g_ids]
    lea     rcx, [bot_on_dispatch]
    mov     r8, bot
    mov     r9, r14
    call    shard_spawn_all
    ; wait for signals / shards
    call    shard_join_all
    mov     rdi, LOG_INFO
    lea     rsi, [m_mod]
    lea     rdx, [i_stopped]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    ; cleanup
    lea     rdi, [gb_resp]
    call    buf_free
    mov     rax, [bot + bot_ctx.rest]
    test    rax, rax
    jz      .no_rest
    mov     rdi, rax
    call    rest_destroy
.no_rest:
    cmp     qword [bot + bot_ctx.db], 0
    je      .no_db
    mov     rdi, [bot + bot_ctx.db]
    call    db_close
.no_db:
    mov     rdi, [rel cfgp]
    test    rdi, rdi
    jz      .skip_cfg_free
    call    pg_config_free
.skip_cfg_free:
    xor     eax, eax               ; main returns 0 (EDI was arg-only)
.exit_now:
    add     rsp, 56
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

.db_fail:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_db]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    mov     eax, EXIT_FAILURE
    jmp     .exit_now
.rest_fail:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_rest]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    mov     eax, EXIT_FAILURE
    jmp     .exit_now

section .rodata
s_base:   db REST_BASE_DEFAULT, 0
p_gwb:    db "/gateway/bot", 0

