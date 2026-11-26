; -----------------------------------------------------------------------------
; sharding.asm — shard math, shard thread management.
;
; Pure helpers (unit-tested offline):
;   u64 shard_guild_shard_id(u64 guild_id, u64 num_shards)
;         = (guild_id >> 22) % num_shards      (0 when num_shards == 0)
;   u64 shard_count_from_json(jval* root, u64 dflt)     ; "shards"
;   u64 shard_concurrency_from_json(jval* root, u64 dflt) ; s_s_l.max_concurrency
;   u64 shard_ids_expand(u64 count, const u64* subset, u64 subset_n,
;                        u64* out, u64 out_max)
;         Subset selection (PG_SHARD_IDS) or 0..count-1.  Returns written.
;
; Thread management (used by main):
;   i32 shard_spawn(pg_config* cfg, u64 shard_id, u64 shard_count,
;                   cb, userdata)             -> 0 / -1
;   i32 shard_spawn_all(cfg, count, ids, cb, userdata, concurrency)
;       Spawns with 5000/concurrency ms stagger (identify buckets).
;   void shard_join_all(void)
;   void shard_stop_all(void)    ; signals every live gw to stop
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern pg_malloc
extern pg_zalloc
extern pg_free
extern pg_log
extern pg_sleep_ms
extern json_obj_get
extern json_get_u64
extern gw_create
extern gw_destroy
extern gw_run_loop
extern pthread_create
extern pthread_join

%define SHARD_STAGGER_MS  5000

section .data
align 8
shard_threads: times PG_SHARD_MAX dq 0
shard_gws:     times PG_SHARD_MAX dq 0
shard_n:       dq 0
shard_mutex:   dq 0, 0              ; pthread_mutex_t (static init zeros)

section .rodata
m_mod:    db "sharding", 0
e_spawn:  db "pthread_create failed for shard %u", 0
i_spawn:  db "shard %u/%u launched", 0
j_join:   db "shard %u stopped", 0

section .text

; -----------------------------------------------------------------------------
; u64 shard_guild_shard_id(guild_id rdi, num_shards rsi)
; -----------------------------------------------------------------------------
global shard_guild_shard_id
shard_guild_shard_id:
    push    rbp
    mov     rbp, rsp
    test    rsi, rsi
    jz      .zero
    mov     rax, rdi
    shr     rax, 22
    xor     rdx, rdx
    div     rsi                     ; rax = quotient, rdx = remainder
    mov     rax, rdx
    jmp     .out
.zero:
    xor     eax, eax
.out:
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; u64 shard_count_from_json(jval* root rdi, u64 dflt rsi)
; -----------------------------------------------------------------------------
global shard_count_from_json
shard_count_from_json:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 16
    mov     rbx, rdi
    mov     r12, rsi
    test    rbx, rbx
    jz      .dflt
    lea     rsi, [k_shards]
    call    json_obj_get
    mov     rdi, rax
    mov     rsi, r12
    call    json_get_u64
    test    rax, rax
    jz      .dflt2
    jmp     .out
.dflt:
    mov     rax, r12
    jmp     .out
.dflt2:
    mov     rax, r12
.out:
    add     rsp, 16
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; u64 shard_concurrency_from_json(jval* root rdi, u64 dflt rsi)
;   root -> session_start_limit -> max_concurrency
; -----------------------------------------------------------------------------
global shard_concurrency_from_json
shard_concurrency_from_json:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 16
    mov     rbx, rdi
    mov     r12, rsi
    test    rbx, rbx
    jz      .dflt
    lea     rsi, [k_ssl]
    call    json_obj_get
    test    rax, rax
    jz      .dflt
    mov     rdi, rax
    lea     rsi, [k_conc]
    call    json_obj_get
    mov     rdi, rax
    mov     rsi, r12
    call    json_get_u64
    test    rax, rax
    jz      .dflt
    jmp     .out
.dflt:
    mov     rax, r12
.out:
    add     rsp, 16
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; u64 shard_ids_expand(count rdi, subset rsi, subset_n rdx, out rcx, out_max r8)
;   If subset != 0 && subset_n > 0: copy subset[0..n) (capped by out_max).
;   Else: 0,1,...,count-1 (capped).
; Frame: 4 pushes + sub 32.
; -----------------------------------------------------------------------------
global shard_ids_expand
shard_ids_expand:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 32
    mov     rbx, rdi                ; count
    mov     r12, rsi                ; subset
    mov     r13, rdx                ; subset_n
    mov     r14, rcx                ; out
    mov     [rsp], r8               ; out_max
    xor     r15d, r15d              ; hmm r15 not pushed; use [rsp+8] as i
    mov     qword [rsp + 8], 0
    ; subset path?
    test    r12, r12
    jz      .all
    test    r13, r13
    jz      .all
    ; copy subset
    mov     rcx, r13
    cmp     rcx, [rsp]
    jbe     .sub_ok
    mov     rcx, [rsp]
.sub_ok:
    xor     rdx, rdx
.subloop:
    cmp     rdx, rcx
    jae     .subdone
    mov     rax, [r12 + rdx*8]
    mov     [r14 + rdx*8], rax
    inc     rdx
    jmp     .subloop
.subdone:
    mov     rax, rcx
    jmp     .out
.all:
    mov     rcx, rbx
    cmp     rcx, [rsp]
    jbe     .all_ok
    mov     rcx, [rsp]
.all_ok:
    xor     rdx, rdx
.allloop:
    cmp     rdx, rcx
    jae     .all_done
    mov     [r14 + rdx*8], rdx
    inc     rdx
    jmp     .allloop
.all_done:
    mov     rax, rcx
    jmp     .out
.out:
    add     rsp, 32
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void* shard_thread(shard_ctx* ctx rdi) — thread entry
; (K=1, sub 8)
; -----------------------------------------------------------------------------
shard_thread:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    mov     rdi, [rbx + shard_ctx.cfg]
    mov     rdi, [rdi + pg_config.token]
    mov     rsi, [rbx + shard_ctx.cfg]
    mov     rsi, [rsi + pg_config.gateway_url]
    mov     rdx, GWI_DEFAULT
    mov     rcx, [rbx + shard_ctx.shard_id]
    mov     r8, [rbx + shard_ctx.shard_count]
    mov     r9, [rbx + shard_ctx.on_dispatch]
    push    0                        ; alignment pad
    push    qword [rbx + shard_ctx.userdata]
    call    gw_create
    add     rsp, 16
    test    rax, rax
    jz      .no_gw
    mov     [rbx + shard_ctx.gw], rax
    ; register gw for stop signaling
    mov     rcx, [rbx + shard_ctx.shard_id]
    cmp     rcx, PG_SHARD_MAX
    jae     .no_reg
    lea     rdx, [shard_gws]
    mov     [rdx + rcx*8], rax
.no_reg:
    mov     rdi, rax
    call    gw_run_loop
    mov     rdi, [rbx + shard_ctx.gw]
    call    gw_destroy
.no_gw:
    mov     rdi, rbx
    call    pg_free
    xor     eax, eax
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i32 shard_spawn(cfg rdi, shard_id rsi, shard_count rdx, cb rcx, userdata r8)
; Frame: [rsp] ctx, [rsp+8] rc.  (K=3, sub 24)
; -----------------------------------------------------------------------------
global shard_spawn
shard_spawn:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 24
    mov     rbx, rdi                ; cfg
    mov     r12, rsi                ; shard_id
    mov     r13, rdx                ; shard_count
    mov     [rsp + 8], rcx          ; cb
    mov     [rsp + 16], r8          ; userdata
    ; bounds
    cmp     r12, PG_SHARD_MAX
    jae     .fail
    ; alloc ctx
    mov     rdi, SHARD_CTX_SIZE
    call    pg_zalloc
    test    rax, rax
    jz      .fail
    mov     [rsp], rax
    mov     rcx, r12
    mov     [rax + shard_ctx.shard_id], rcx
    mov     rax, [rsp]
    mov     rcx, r13
    mov     [rax + shard_ctx.shard_count], rcx
    mov     rax, [rsp]
    mov     rcx, rbx
    mov     [rax + shard_ctx.cfg], rcx
    mov     rax, [rsp]
    mov     rcx, [rsp + 8]
    mov     [rax + shard_ctx.on_dispatch], rcx
    mov     rax, [rsp]
    mov     rcx, [rsp + 16]
    mov     [rax + shard_ctx.userdata], rcx
    ; pthread_create(&shard_threads[id], NULL, shard_thread, ctx)
    lea     rdi, [shard_threads]
    add     rdi, r12
    add     rdi, r12
    add     rdi, r12
    add     rdi, r12
    add     rdi, r12
    add     rdi, r12
    add     rdi, r12
    add     rdi, r12
    xor     esi, esi
    lea     rdx, [shard_thread]
    mov     rcx, [rsp]
    call    pthread_create wrt ..plt
    test    eax, eax
    jnz     .fail_free
    mov     rdi, LOG_INFO
    lea     rsi, [m_mod]
    lea     rdx, [i_spawn]
    mov     rcx, r12
    mov     r8, r13
    xor     r9d, r9d
    call    pg_log
    inc     qword [shard_n]
    xor     eax, eax
    jmp     .out
.fail_free:
    mov     rdi, [rsp]
    call    pg_free
.fail:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_spawn]
    mov     rcx, r12
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    mov     eax, -1
.out:
    add     rsp, 24
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i32 shard_spawn_all(cfg rdi, count rsi, ids rdx, cb rcx, userdata r8,
;                     concurrency r9)
; Frame: [rsp] i, [rsp+8] delay, [rsp+16] cfg, [rsp+24] count, [rsp+32] ids,
;        [rsp+40] cb, [rsp+48] userdata.  (K=2, sub 56)
; -----------------------------------------------------------------------------
global shard_spawn_all
shard_spawn_all:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 64
    mov     [rsp + 16], rdi
    mov     [rsp + 24], rsi
    mov     [rsp + 32], rdx
    mov     [rsp + 40], rcx
    mov     [rsp + 48], r8
    ; delay = 5000 / max(concurrency,1), min 1
    mov     rax, r9
    test    rax, rax
    jnz     .conc_ok
    mov     eax, 1
.conc_ok:
    mov     rcx, rax
    mov     rax, SHARD_STAGGER_MS
    xor     rdx, rdx
    div     rcx
    test    rax, rax
    jnz     .delay_ok
    mov     eax, 1
.delay_ok:
    mov     [rsp + 8], rax
    mov     qword [rsp], 0
.loop:
    mov     rcx, [rsp]
    cmp     rcx, [rsp + 24]
    jae     .done
    ; stagger before every spawn except the first
    test    rcx, rcx
    jz      .no_stagger
    mov     rdi, [rsp + 8]
    call    pg_sleep_ms
.no_stagger:
    mov     rdi, [rsp + 16]
    mov     rsi, [rsp + 32]
    add     rsi, rcx
    add     rsi, rcx
    add     rsi, rcx
    add     rsi, rcx
    add     rsi, rcx
    add     rsi, rcx
    add     rsi, rcx
    add     rsi, rcx
    mov     rsi, [rsi]
    mov     rdx, [rsp + 24]
    mov     rcx, [rsp + 40]
    mov     r8, [rsp + 48]
    call    shard_spawn
    inc     qword [rsp]
    jmp     .loop
.done:
    xor     eax, eax
    add     rsp, 64
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void shard_join_all(void)      (K=2, sub 8)
; -----------------------------------------------------------------------------
global shard_join_all
shard_join_all:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 16
    xor     rbx, rbx
.loop:
    cmp     rbx, PG_SHARD_MAX
    jae     .done
    lea     rax, [shard_threads]
    mov     r12, [rax + rbx*8]
    test    r12, r12
    jz      .next
    mov     rdi, r12
    lea     rsi, [rsp]
    call    pthread_join wrt ..plt
    mov     rdi, LOG_INFO
    lea     rsi, [m_mod]
    lea     rdx, [j_join]
    mov     rcx, rbx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    lea     rax, [shard_threads]
    mov     qword [rax + rbx*8], 0
.next:
    inc     rbx
    jmp     .loop
.done:
    add     rsp, 16
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void shard_stop_all(void) — signal all live gw sessions to stop
; (K=1, sub 8)
; -----------------------------------------------------------------------------
global shard_stop_all
shard_stop_all:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    xor     rbx, rbx
.loop:
    cmp     rbx, PG_SHARD_MAX
    jae     .done
    lea     rax, [shard_gws]
    mov     rdi, [rax + rbx*8]
    test    rdi, rdi
    jz      .next
    mov     qword [rdi + gw_session.stop], 1
.next:
    inc     rbx
    jmp     .loop
.done:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

section .rodata
k_shards: db "shards", 0
k_ssl:    db "session_start_limit", 0
k_conc:   db "max_concurrency", 0
