; -----------------------------------------------------------------------------
; cmd_play — /play command handler.
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern inter_reply
extern inter_reply_text
extern pl_find
extern pl_get_or_create
extern pthread_mutex_lock
extern pthread_mutex_unlock
extern res_resolve
extern res_free
extern track_create
extern pl_send_gateway_join
extern pl_enqueue
extern buf_reset
extern buf_printf
extern buf_append_ch
extern buf_init
extern buf_free

section .rodata
m_novc: db "You must join a voice channel first.", 0
m_noinput: db "Missing query.", 0
m_gate: db "YouTube blocked this server (bot check). Use a direct media URL instead.", 0
m_nores: db "No results found.", 0
m_net: db "Search/resolve failed — try again or use a direct URL.", 0
m_oom: db "Out of memory.", 0
j_added: db "Queued %s", 0
j_added_emb: db `{"embeds":[{"title":"Queued","description":"%s","color":3066993}]}`, 0

section .bss
alignb 16
replybuf: resq 4
embedbuf: resq 4
section .text
global cmd_play
cmd_play:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 72
    mov     rbx, rdi                ; ctx
    ; member must be in a voice channel
    cmp     qword [rbx + inter_ctx.voice_ch], 0
    jne     .in_vc
    mov     rdi, rbx
    lea     rsi, [m_novc]
    call    inter_reply_text
    jmp     .out
.in_vc:
    ; player
    mov     rdi, [rbx + inter_ctx.bot]
    mov     rsi, [rbx + inter_ctx.guild_id]
    mov     rdx, [rbx + inter_ctx.voice_ch]
    call    pl_get_or_create
    test    rax, rax
    jz      .fail_oom
    mov     r12, rax
    ; resolve input (rest under mutex)
    mov     rax, [rbx + inter_ctx.bot]
    lea     rdi, [rax + bot_ctx.rest_mutex]
    call    pthread_mutex_lock
    mov     rax, [rbx + inter_ctx.bot]
    mov     rdi, [rax + bot_ctx.rest]
    mov     rsi, [rbx + inter_ctx.value]
    test    rsi, rsi
    jz      .no_input
    lea     rdx, [rsp]
    call    res_resolve
    mov     r13, rax
    mov     rax, [rbx + inter_ctx.bot]
    lea     rdi, [rax + bot_ctx.rest_mutex]
    call    pthread_mutex_unlock
    jmp     .resolved
.no_input:
    mov     rax, [rbx + inter_ctx.bot]
    lea     rdi, [rax + bot_ctx.rest_mutex]
    call    pthread_mutex_unlock
    mov     rdi, rbx
    lea     rsi, [m_noinput]
    call    inter_reply_text
    jmp     .out
.resolved:
    cmp     r13, 0
    jne     .resolve_err
    ; kind ok? build track
    lea     rax, [rsp]
    cmp     qword [rax + res_result.kind], RES_KIND_ERROR
    je      .resolve_err2
    ; track_create(key, title, url, dur, req_id, req_name)
    lea     rax, [rsp]
    mov     rdx, 0                  ; url: direct keys use key as url
    cmp     qword [rax + res_result.kind], RES_KIND_DIRECT
    jne     .url_ok
    mov     rdx, [rax + res_result.key]
.url_ok:
    mov     rdi, [rax + res_result.key]
    mov     rsi, [rax + res_result.title]
    mov     rcx, [rax + res_result.dur_ms]
    mov     r8, [rbx + inter_ctx.user_id]
    mov     r9, [rbx + inter_ctx.user_name]
    call    track_create
    test    rax, rax
    jz      .fail_oom
    mov     r14, rax
    ; gateway join voice
    mov     rdi, [rbx + inter_ctx.gw]
    mov     rsi, [rbx + inter_ctx.guild_id]
    mov     rdx, [rbx + inter_ctx.voice_ch]
    call    pl_send_gateway_join
    ; enqueue
    mov     rdi, r12
    mov     rsi, r14
    call    pl_enqueue
    ; reply
    lea     rdi, [replybuf]
    call    buf_reset
    lea     rdi, [replybuf]
    lea     rsi, [j_added]
    mov     rdx, [r14 + track_t.title]
    call    buf_printf
    lea     rdi, [replybuf]
    xor     esi, esi
    call    buf_append_ch
    ; free resolve strings
    lea     rdi, [rsp]
    call    res_free
    ; embed-style reply
    lea     rdi, [embedbuf]
    call    buf_reset
    lea     rdi, [embedbuf]
    lea     rsi, [j_added_emb]
    mov     rdx, [replybuf + buf_t.data]
    call    buf_printf
    lea     rdi, [embedbuf]
    xor     esi, esi
    call    buf_append_ch
    mov     rdi, [rbx + inter_ctx.bot]
    mov     rsi, [rbx + inter_ctx.id]
    mov     rdx, [rbx + inter_ctx.token]
    mov     rcx, [embedbuf + buf_t.data]
    call    inter_reply
    jmp     .out
.resolve_err:
.resolve_err2:
    ; map error
    lea     rax, [rsp]
    mov     rax, [rax + res_result.err]
    cmp     rax, RES_ERR_BOTGATE
    jne     .not_gate
    mov     rdi, rbx
    lea     rsi, [m_gate]
    call    inter_reply_text
    jmp     .out_free
.not_gate:
    cmp     rax, RES_ERR_NO_RESULT
    jne     .not_nores
    mov     rdi, rbx
    lea     rsi, [m_nores]
    call    inter_reply_text
    jmp     .out_free
.not_nores:
    mov     rdi, rbx
    lea     rsi, [m_net]
    call    inter_reply_text
.out_free:
    lea     rdi, [rsp]
    call    res_free
    jmp     .out
.fail_oom:
    mov     rdi, rbx
    lea     rsi, [m_oom]
    call    inter_reply_text
.out:
    add     rsp, 72
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret
